import SwiftUI
import WoodruffKit

/// Watch: Movies and TV Shows from the TV's Google Drive, laid out like the Apple TV app: a featured billboard,
/// Continue Watching, Recently Added, Movies and TV Shows. Plays on the remote's TV, any TV, or all of them.
struct WatchView: View {
    #if os(tvOS)
    /// Where the title page open on [library] is kept between launches.
    static func keptTitleKey(_ library: String?) -> String { "tv.openTitle.\(library ?? "all")" }
    #endif
    @Environment(Fleet.self) private var fleet
    @Namespace private var zoom
    @State private var home: WatchHome?
    /// What each library last answered this page, and when (`answerKey`). Kept outside the page, which the Mac builds
    /// again at each visit: back within half a minute, the page shows it at once (it showed the app's own copy, older,
    /// with a film just taken off Continue Watching still in it).
    private static var lastAnswer: [String: (at: Date, home: WatchHome)] = [:]
    /// An answer with nothing in it, for the rows kept from last time to be drawn under (banner and all) until the
    /// library's own comes: never placeholders while it's read.
    private static let keptRowsOnly: WatchHome? = try? JSONDecoder().decode(WatchHome.self, from: Data(#"{"state":"ready"}"#.utf8))
    /// The screenshot run's title has been opened (once).
    @State private var routedTitle = false
    @State private var error: String?
    @State private var page = 0
    /// The banner can be seen: it hasn't faded away as the page moved down to the rows (`Billboard`'s `paused`).
    @State private var bannerShows = true
    @State private var openTitle: String?
    /// The hub whose library is shown (the remote's TV picks it).
    @State private var loadedHub: String?
    /// The hub `home` came from.
    @State private var homeFrom: String?
    /// Taken off Continue Watching here, hidden until the TV's next answer (which no longer has them).
    @State private var removed: Set<String> = []
    /// The sections being read now (a second read of the same one waits for nothing: it's skipped).
    @State private var readingSections: Set<String> = []
    /// Movies or TV Shows, as on the TV's streaming screen.
    @AppStorage("watch.section") private var section = "movies"
    #if os(tvOS)
    /// Apple TV: the library this page is for ("movies" or "shows"). Movies and TV Shows are two tabs in the sidebar
    /// there (`TVMacRoot`), each with a page of its own, so nothing on the page switches between them.
    var library: String? = nil
    #endif
    /// The TV's library or the Drive one (Settings → Watch).
    @AppStorage("watch.source") private var source = "tv"
    /// The posters' width (fitted to the window on the Mac; on Apple TV its one size, read from across the room).
    #if os(tvOS)
    @State private var posterWidth: CGFloat = TVWatch.poster
    #else
    @State private var posterWidth: CGFloat = 112
    #endif
    #if !os(tvOS)
    /// iPhone, iPad and the Mac: the page's size and the sizes of what's on it (`WatchMetrics`).
    @State private var metrics = WatchMetrics()
    #endif
    /// Every title of each, for its banner and rows, and when it was read.
    @State private var sectionTitles: [String: [Title]] = [:]
    @State private var sectionRead: [String: Date] = [:]
    /// The banner's five and the rows, worked out once per list (not at every redraw: the banner turning every 12
    /// seconds redraws the page).
    @State private var shelves = ShelfCache()
    #if os(iOS) || os(tvOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    #if os(iOS)
    // iPad: whether the top bar has room for this page's controls at its two ends (`PadBar`).
    @Environment(\.tabBarPlacement) private var tabs
    @Environment(\.windowWidth) private var windowWidth
    @Environment(\.verticalSizeClass) private var heightClass
    /// The size of the type on the banner's buttons, as the banner has it (`Billboard`).
    @ScaledMetric(relativeTo: .subheadline) private var buttonType: CGFloat = 15
    #endif

    #if !os(tvOS)
    /// An iPhone on its side with Movies | TV Shows over the banner (a Max has it in its bar): the size of the type on
    /// the banner's buttons, for the room its words need there (`WatchMetrics`). Nil anywhere else.
    private var sideways: CGFloat? {
        #if os(iOS)
        return sizeClass != .regular && heightClass == .compact ? buttonType : nil
        #else
        return nil
        #endif
    }
    #endif

    /// Posters sized so each row fills the page: on the Mac and iPad about 150 points each, as many as fit; 112 on
    /// iPhone. (Apple TV: always `TVWatch.poster`, whatever the page's width. They were fitted as on iPad, about
    /// 160 points each.)
    private func fitPosters(_ w: CGFloat) {
        #if !os(tvOS)
        #if os(iOS)
        guard sizeClass == .regular else { if posterWidth != 112 { posterWidth = 112 }; return }
        let target: CGFloat = 160
        #else
        let target: CGFloat = 150
        #endif
        let fit = fittedPosterWidth(w, target: target)
        if abs(fit - posterWidth) > 0.5 { posterWidth = fit }
        #endif
    }

    private var client: (any WatchSource)? { WatchSources.current(fleet) }

    /// The library shown: "movies" or "shows".
    private var place: String {
        #if os(tvOS)
        // Apple TV: its tab's own.
        if let library { return library }
        #endif
        return section == "shows" ? "shows" : "movies"
    }

    var body: some View {
        // Worked out once for the page: the tiles are handed their pictures' addresses, so none of them looks at the
        // fleet (which would redraw every one whenever the TVs change).
        let client = self.client
        // This page's answer, or what stands in for it until it arrives (`shownHome`).
        let shown = shownHome(client)
        ScrollView {
            #if os(tvOS)
            // Apple TV: the banner first, always there (never unloaded); the rows under it load as they come up.
            VStack(alignment: .leading, spacing: 28) {
                if let h = shown { tvBanner(h, client) }
                shelfStack(shown, client)
            }
            #else
            // iPhone, iPad and the Mac: laid out as the Apple TV's. The banner (the whole page) first, then the rows,
            // the first of them over the banner's foot.
            VStack(alignment: .leading, spacing: 28) {
                cinemaTop(shown, client)
                shelfStack(shown, client)
            }
            #endif
        }
        #if os(tvOS)
        // Apple TV: the page's scrolling, in the banner's hands (back on its Play, the page goes back to its top).
        .modifier(WatchScrollReader())
        #else
        // The Apple TV's shape: under the bars at the page's top, its size known to everything on it (`WatchPageShape`).
        .modifier(WatchPageShape(metrics: $metrics, sideways: sideways))
        #endif
        .scrollIndicators(.hidden)
        // Pulled down: the rows read again too (otherwise at most every ten minutes), the Drive library's folders first,
        // so a film just added is in Recently Added. On the page's own scrolling only: put on the page as a whole, it
        // reached the title pages and See All opened from it too, and pulling a title's page down read all of Watch
        // again instead.
        .refreshable {
            if let drive = client as? DriveLibrary { await drive.refresh(force: true) }
            await load(rows: true)
        }
        #if os(macOS)
        // Scrolling down fades the bar's row with Movies | TV Shows away; scrolling up brings it back. (How far down,
        // kept within the page's ends, so the bounce at either end doesn't count.)
        .onScrollGeometryChange(for: CGFloat.self, of: { g in
            let end = g.contentSize.height + g.contentInsets.top + g.contentInsets.bottom - g.containerSize.height
            return min(max(0, g.contentOffset.y + g.contentInsets.top), max(0, end))
        }) { old, new in
            MacWatchScroll.shared.follow(from: old, to: new)
        }
        .onDisappear { MacWatchScroll.shared.reset() }
        #endif
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { w in fitPosters(w) }
        #if os(tvOS)
        .environment(\.posterWidth, posterWidth)
        #else
        // The page's own sizes, for its rows and tiles (a poster's width with them).
        .environment(\.posterWidth, metrics.width > 0 ? metrics.poster : posterWidth)
        .environment(\.watchMetrics, metrics.width > 0 ? metrics : nil)
        #endif
        #if os(iOS)
        .toolbar {
            if PadBar.ends(sizeClass, tabs, windowWidth) {
                // iPad with room in the top bar: the TV it plays on at the bar's left end and Movies | TV Shows at
                // its right, on the tabs' own row. (They were a row of their own under the tabs.)
                ToolbarItem(placement: .topBarLeading) { TVPicker() }
                    .sharedBackgroundVisibility(.hidden)
                // (200 points: with the paintbrush beside it, it stays clear of the tabs in the middle of the bar on
                // an 11-inch iPad on its side, where each end of the bar has about 300.)
                ToolbarItem(placement: .topBarTrailing) { sectionPicker.frame(width: 200) }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .principal) {
                    // iPad: Movies | TV Shows on the same row as the TV.
                    HStack(spacing: 12) {
                        TVPicker()
                        if sizeClass == .regular { sectionPicker.frame(width: 260) }
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
            // The paintbrush (the Drive library's): cleans up posters and names.
            if source == "drive" {
                ToolbarItem(placement: .topBarTrailing) { WatchCleanupButton() }
            }
        }
        #else
        // The window's own bar has the search; the TV that plays is picked at the top of the page.
        // The TV it plays on and Movies | TV Shows are in the window's top bar.
        #endif
        .inlineTitle()
        #if os(macOS)
        .navigationTitle("Watch")
        #endif
        .navigationDestination(for: LibraryRef.self) { LibraryGrid(place: $0.place, genre: $0.genre, sort: $0.sort ?? "az") }
        .titleSheet(Binding(get: { openTitle.map { TitleRef(id: $0) } }, set: { openTitle = $0?.id })) { (ref: TitleRef) in
            #if os(tvOS)
            TitleSheet(id: ref.id)
            #else
            TitleSheet(id: ref.id).zoomDestination(ref.id, zoom)
            #endif
        }
        .closesWhenPageAsked { openTitle = nil }
        .environment(\.openTitle, OpenTitleAction(page: "watch") { openTitle = $0 })
        #if os(tvOS)
        // The title page open on this library, kept: after an update (the app closed and opened again by the Mac
        // Studio) or the system ending the app, it opens on that page again, not the top of the library.
        .onChange(of: openTitle) { _, now in UserDefaults.standard.set(now, forKey: Self.keptTitleKey(library)) }
        .onAppear {
            if openTitle == nil, let kept = UserDefaults.standard.string(forKey: Self.keptTitleKey(library)), !kept.isEmpty {
                openTitle = kept
            }
        }
        // Home asked for from the Top Shelf (`TVHomeAsked`): the title's page over this one closes. It's over every
        // page, so it stayed up over Home.
        .onChange(of: TVHomeAsked.shared.count) { _, _ in openTitle = nil }
        #endif
        .environment(\.zoomNamespace, zoom)
        // Marked watched or taken off Continue Watching on a page outside Watch (the Search tab, the Mac's See All):
        // the same, as it happens or when Watch is back on screen.
        .onChange(of: WatchMarks.shared.count) { _, _ in marksChanged() }
        .onAppear { marksChanged() }
        // Marked watched or taken off Continue Watching anywhere in Watch: gone at once, then asked again.
        .environment(\.watchChanged, WatchChanged(page: "watch") { key in
            if let key { withAnimation(.smooth) { _ = removed.insert(key) } }
            otherSectionsDue()
            Task {
                await load()
                await loadSection(force: true)
            }
        })
        // A film or episode played on this device stopped: Continue Watching (and each Resume) shows where it was left
        // off at once, not a minute later. The same when the family's other devices' places come in to the Drive
        // library (the share as the app comes back on screen runs behind the page). Heard by a view of its own: heard
        // here, the whole page was drawn again for it as it came back from the film, before anything on it had changed.
        .background {
            StoppedWatcher(stopped: {
                otherSectionsDue()
                Task {
                    await load()
                    if client?.sourceID == "drive" { await loadSection(force: true) }
                }
            }, synced: {
                // (The TV's library has its own Continue Watching.)
                guard client?.sourceID == "drive" else { return }
                otherSectionsDue()
                Task {
                    await load()
                    await loadSection(force: true)
                }
            })
        }
        #if !os(tvOS)
        // Movies | TV Shows (on the Mac, switched in the window's top bar). (Not on Apple TV, where each has a page
        // of its own: the other tab being opened is no reason to start this page's banner again.)
        .onChange(of: section) { _, _ in
            page = 0
            Task { await loadSection(force: false) }
        }
        #endif
        // Again from the start when the remote moves to a TV with another library.
        .task(id: client?.sourceID) { await loop() }
        // A Google token ready before Play is pressed (fetching one then adds a round trip to the start), lasting most
        // of an hour: Play on the banner or a poster's menu starts without a title's page warming one up, and one with
        // under 15 minutes left sends a film the slower way. Looked at every 10 minutes while Watch is open.
        .task {
            while !Task.isCancelled, GoogleDrive.signedIn {
                _ = try? await GoogleDrive.token(minLife: 2700)
                try? await Task.sleep(nanoseconds: 600_000_000_000)
            }
        }
        // The other library picked in Settings → Watch: its titles, read afresh.
        .onChange(of: source) { _, _ in
            sectionTitles = [:]
            sectionRead = [:]
            Task { await load() }
        }
        // Something started, paused or stopped on a TV: Continue Watching follows (the TV saves where it got to).
        .background {
            PlayingWatcher {
                guard home != nil else { return }
                await load()
            }
        }
        // The screenshot run (-route title) opens a title's page: the sample show, or the first title a real library
        // shows (a Mac reads its own library even with sample TVs): its banner's, else its rows' (the Drive library's
        // answer, and the rows kept from last time before it, have no banner of their own).
        .onChange(of: shown == nil, initial: true) { _, _ in
            guard !routedTitle, UserDefaults.standard.string(forKey: "route") == "title", let h = shown else { return }
            let first: String? = ((h.featured ?? []) + (h.recent ?? [])).first?.id ?? sectionTitles[place]?.first?.id
            guard let id = Demo.isOn ? "t_backyard_science" : first else { return }
            routedTitle = true
            openTitle = id
        }
        // How long Watch takes to show its titles (Settings → General → Speed).
        .background { TimingProbe(name: "Watch", ready: shown != nil) }
    }

    /// The page: Movies | TV Shows on iPhone, then the banner and the rows, or why there are none. (Search is the tab
    /// bar's own tab on iPhone and iPad: `SearchPage`.)
    @ViewBuilder private func shelfStack(_ shown: WatchHome?, _ client: (any WatchSource)?) -> some View {
        LazyVStack(alignment: .leading, spacing: 28) {
            if let h = shown {
                content(h, client)
            } else if let error {
                VStack(spacing: 14) {
                    EmptyState(symbol: "wifi.exclamationmark", title: "Can’t Load the Library", message: error)
                    ActionButton(action: { await load() }) { Text("Try Again") }
                        .buttonStyle(.glass)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 80)
            } else {
                WatchPlaceholder()
            }
        }
        .padding(.bottom, 30)
    }

    @ViewBuilder private func content(_ h: WatchHome, _ client: (any WatchSource)?) -> some View {
        if h.state != "ready" && (h.featured ?? []).isEmpty && (h.continue ?? []).isEmpty {
            EmptyState(symbol: "film.stack", title: stateTitle(h.state), message: stateMessage(h.state, tv: h.tv, drive: client?.sourceID == "drive")).padding(.top, 60)
        }
        // Movies or TV Shows, as on the TV: the day's five across the top, then the rows.
        let place = self.place
        let titles = sectionTitles[place] ?? []
        let watchingIDs = Self.watchingIDs(h, place: place)
        let worked = shelves.get(place: place, titles: titles, shown: watchingIDs)
        // (The banner is above the rows: `tvBanner` on Apple TV, `cinemaTop` elsewhere.)
        let watching = (h.continue ?? []).filter { !removed.contains($0.key) && ($0.kind == "show") == (place == "shows") }
        if !watching.isEmpty {
            // Wide stills, each its title's own wide picture (the row's titles have them).
            ShelfRow("Continue Watching") {
                ForEach(watching) { ContinueTile(item: $0, poster: client?.artURL($0.poster), still: client?.artURL(worked.wide[$0.titleId ?? ""])) }
            }
        }
        ForEach(worked.rows, id: \.name) { row in
            ShelfRow(row.name, all: LibraryRef(place: place, genre: row.genre, sort: row.name == "Top Rated" ? "rated" : row.name == "Recently Added" ? "recent" : nil)) {
                ForEach(row.titles) { PosterTile(title: $0, poster: client?.artURL($0.poster)) }
            }
            // As the row comes into view, the posters further along it are fetched ahead (a few at a time, on disk
            // only), so scrolling sideways never waits on one.
            .task(id: row.name + place) {
                // A moment after the row shows, so the posters on screen are asked for first.
                try? await Task.sleep(nanoseconds: 400_000_000)
                await ShelfWarmer.warm(row.titles.prefix(18).compactMap { client?.artURL($0.poster) })
            }
        }
    }

    #if !os(tvOS)
    /// iPhone, iPad and the Mac: the banner, the whole page, with the first row over its foot, as the Apple TV's. (It
    /// was a card across the top of the page.) Until the library has something for it, just room for the bars at
    /// the page's top.
    @ViewBuilder private func cinemaTop(_ shown: WatchHome?, _ client: (any WatchSource)?) -> some View {
        let m = metrics
        let place = self.place
        let titles = sectionTitles[place] ?? []
        let watching = (shown?.continue ?? []).filter { ($0.kind == "show") == (place == "shows") }
        let worked = shelves.get(place: place, titles: titles, shown: Set(watching.compactMap(\.titleId)))
        // Until the whole list is read, the library's own featured titles, so the banner shows at once.
        let featured = worked.featured.isEmpty ? (shown?.featured ?? []).filter { ($0.kind == "show") == (place == "shows") } : worked.featured
        // The first row is Continue Watching's stills when there's anything in it (less what was just taken off it
        // here), else a row of posters, which is taller and so starts higher.
        let rowsTop = m.rowsTop(stills: watching.contains(where: { !removed.contains($0.key) }), sideways: sideways)
        // How far the page has to move before the banner has faded away.
        let fade = max(300, m.height * 0.6)
        ZStack(alignment: .top) {
            if m.width > 0, shown != nil, !featured.isEmpty {
                Billboard(titles: featured, page: $page, client: client, metrics: m, rowsTop: rowsTop, sideways: sideways,
                          paused: openTitle != nil || !bannerShows)
                    .id(place)
                    // Fading out as the page moves down to the rows (and back in on the way up), as the Apple TV's.
                    .visualEffect { c, p in c.opacity(max(0, min(1, 1 + p.frame(in: .scrollView).minY / fade))) }
                    // Whether any of it can still be seen.
                    .onGeometryChange(for: Bool.self, of: { $0.frame(in: .scrollView).minY > -fade }) { shows in bannerShows = shows }
                    // The banner is the whole page; the rows start at `rowsTop` (the stack puts 28 points between
                    // the banner and them).
                    .padding(.bottom, rowsTop - 28 - m.banner)
            } else {
                // No banner (yet): the page starts under the bars at its top.
                Color.clear.frame(height: m.top)
            }
            #if os(iOS)
            // iPhone: Movies | TV Shows over the banner's top, under the title bar (on iPad it's in the bar).
            if sizeClass != .regular {
                sectionPicker
                    .padding(.horizontal)
                    .padding(.top, max(m.top, 59) + 8)
            }
            #endif
        }
    }
    #endif

    #if os(tvOS)
    /// Apple TV: the banner, the whole screen, with the first row over its foot, far enough up that all of the row
    /// shows (it was cut off by the bottom of the screen). Always there (not in the lazy stack of rows, which unloads
    /// what's scrolled off: Up from the first row then found nothing above it and went to the sidebar).
    @ViewBuilder private func tvBanner(_ h: WatchHome, _ client: (any WatchSource)?) -> some View {
        let place = self.place
        let titles = sectionTitles[place] ?? []
        let watching = (h.continue ?? []).filter { ($0.kind == "show") == (place == "shows") }
        let worked = shelves.get(place: place, titles: titles, shown: Set(watching.compactMap(\.titleId)))
        // Until the whole list is read, the library's own featured titles, so the banner shows at once.
        let featured = worked.featured.isEmpty ? (h.featured ?? []).filter { ($0.kind == "show") == (place == "shows") } : worked.featured
        // The first row is Continue Watching's stills when there's anything in it (less what was just taken off it
        // here), else a row of posters, which is taller and so starts higher.
        let rowsTop = watching.contains(where: { !removed.contains($0.key) }) ? TVWatch.stillsTop : TVWatch.postersTop
        ZStack(alignment: .top) {
            if !featured.isEmpty {
                Billboard(titles: featured, page: $page, client: client, rowsTop: rowsTop, paused: openTitle != nil || !bannerShows)
                    // Fading out as the page moves down to the rows (and back in on the way up), as the TV app's does.
                    .visualEffect { c, p in c.opacity(max(0, min(1, 1 + p.frame(in: .scrollView).minY / 650))) }
                    // Whether any of it can still be seen.
                    .onGeometryChange(for: Bool.self, of: { $0.frame(in: .scrollView).minY > -650 }) { shows in bannerShows = shows }
                    // The banner is the whole screen (1080); the rows start at `rowsTop` (the stack puts 28 points
                    // between the banner and them).
                    .padding(.bottom, rowsTop - 28 - 1080)
            } else {
                // No banner yet (nothing with a wide picture): room for the sidebar's corner above the first row.
                Color.clear.frame(height: 140)
            }
        }
        // The top of the page, for the banner to send the page back to (`WatchScrollReader`).
        .id(WatchScrollReader.top)
    }
    #endif

    /// Movies | TV Shows above the banner.
    private var sectionPicker: some View {
        Picker("Library", selection: $section) {
            Text("Movies").tag("movies")
            Text("TV Shows").tag("shows")
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 420)
        .labelsHidden()
        .frame(maxWidth: 300)
        .frame(maxWidth: .infinity)

    }

    /// The titles in [h]'s Continue Watching for [place] (left out of the rows under it).
    private static func watchingIDs(_ h: WatchHome?, place: String) -> Set<String> {
        Set((h?.continue ?? []).filter { ($0.kind == "show") == (place == "shows") }.compactMap(\.titleId))
    }

    /// What the page shows for [client]'s library: its own answer, never the last TV's once the remote has moved to
    /// another (its Continue Watching isn't this one's). Until that arrives, so that Watch opens with its banner and
    /// shelves instead of placeholders: the answer this page had moments ago (the Mac builds it again at each visit);
    /// else the library the app keeps for the pictures of what's playing, only when it came from this page's TV
    /// (another TV's library may hold titles this one doesn't); else the rows kept from last time, with nothing over
    /// them (the Drive library, which Apple TV always uses: the app keeps no copy of it).
    private func shownHome(_ client: (any WatchSource)?) -> WatchHome? {
        guard let id = client?.sourceID else { return nil }
        if homeFrom == id, let home { return home }
        guard error == nil else { return nil }
        if let last = Self.lastAnswer[answerKey(id)], Date().timeIntervalSince(last.at) < 30 { return last.home }
        if fleet.libraryFrom == id, let kept = fleet.library { return kept }
        if loadedHub == id, !(sectionTitles[place] ?? []).isEmpty { return Self.keptRowsOnly }
        return nil
    }

    /// The library the page shows, as `body` works it out.
    private var showing: WatchHome? { shownHome(client) }

    /// The marks made outside Watch (`WatchMarks`) that its rows were last read again for, by page: on Apple TV,
    /// Movies and TV Shows are a page each, and both hear each mark (one count for both, the first to hear a mark
    /// took it, and the other's rows kept the old Play).
    private static var marksRead: [String: Int] = [:]
    private var marksKey: String {
        #if os(tvOS)
        return library ?? "all"
        #else
        return "all"
        #endif
    }

    /// Titles marked outside Watch since its rows were last read for them: the one taken off Continue Watching goes at
    /// once, and Continue Watching and the rows are read again.
    private func marksChanged() {
        let now = WatchMarks.shared.count
        let mine = marksKey
        // (A page heard for the first time reads its rows as it opens anyway.)
        guard let read = Self.marksRead[mine] else { Self.marksRead[mine] = now; return }
        guard now != read else { return }
        Self.marksRead[mine] = now
        if let key = WatchMarks.shared.removed { withAnimation(.smooth) { _ = removed.insert(key) } }
        otherSectionsDue()
        Task {
            await load()
            await loadSection(force: true)
        }
    }

    /// A change was heard (a mark, a film stopped, the family's places): the section not shown is read again when
    /// it's next shown, not up to ten minutes on. Only the shown one is read now, and the other's banner and posters
    /// kept their old Play: a title finished, marked watched or taken off Continue Watching since played from its old
    /// place, and was back in Continue Watching on every device. (Not the shown one: its read is under way.)
    private func otherSectionsDue() {
        for p in Array(sectionRead.keys) where p != place { sectionRead[p] = nil }
    }

    /// `lastAnswer`'s key for [source]'s library: on Apple TV with the page's own (Movies and TV Shows are two pages,
    /// each reading on its own: TV Shows opened just after Movies was read waited, showing its own older answer).
    private func answerKey(_ source: String) -> String {
        #if os(tvOS)
        return source + "|" + place
        #else
        return source
        #endif
    }

    /// Every title of the section shown (a page at a time from the library), for its banner and rows.
    private func loadSection(force: Bool = false) async {
        guard let c = client else { return }
        let place = self.place
        // Read again at most every 10 minutes (Watch asks for its page every minute).
        if !force, sectionTitles[place] != nil, let at = sectionRead[place], Date().timeIntervalSince(at) < 600 { return }
        let source = c.sourceID
        // Already being read (the page asks as it opens, every minute, and when the section or library changes):
        // one read of the whole list at a time. One asked for afresh meanwhile waits for it to finish (half a minute
        // at most) instead of reading the whole list again alongside it (a film closing asked for both at once).
        let reading = source + "|" + place
        if readingSections.contains(reading) {
            guard force else { return }
            let until = Date().addingTimeInterval(30)
            while readingSections.contains(reading), Date() < until, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            // Then read afresh, as asked: the read it waited for may have begun before what it was asked for (a film's
            // place as it closed).
            guard !Task.isCancelled, !readingSections.contains(reading) else { return }
        }
        readingSections.insert(reading)
        defer { readingSections.remove(reading) }
        var all: [Title] = []
        var offset = 0
        // The whole list came (not a read that stopped at a page that failed).
        var complete = false
        while let p = try? await c.library(place: place, sort: "recent", unwatched: false, genre: nil, q: nil, offset: offset, limit: 120) {
            // The remote moved to a TV with another library meanwhile: these are the old one's.
            guard client?.sourceID == source else { return }
            all += p.items
            offset += p.items.count
            // The first page shows at once (the rows fill in as the rest arrives), unless the rows kept from last time
            // are already showing: they stay until the whole list is here.
            if offset == p.items.count, (sectionTitles[place] ?? []).isEmpty {
                await shelves.make(place: place, titles: all, shown: Self.watchingIDs(showing, place: place))
                if client?.sourceID == source, (sectionTitles[place] ?? []).isEmpty { sectionTitles[place] = all }
            }
            if p.items.isEmpty || offset >= p.count || offset >= 3000 { complete = true; break }
        }
        guard client?.sourceID == source else { return }
        // A read that failed partway (a blink in the Wi‑Fi) isn't the library: what's shown stays, and it's read again
        // with the next look. (The newest pages alone were kept as the whole list, here and on disk, and Top Rated and
        // the genre rows made from them, until the next read and on the next launch.)
        guard complete || (sectionTitles[place] ?? []).isEmpty else { return }
        // Its rows worked out before the list is shown (in the page's body, they held up its drawing).
        if !all.isEmpty {
            await shelves.make(place: place, titles: all, shown: Self.watchingIDs(showing, place: place))
            guard client?.sourceID == source else { return }
        }
        if !all.isEmpty || sectionTitles[place] == nil { sectionTitles[place] = all }
        // An empty, failed or partly failed read is tried again with the next one (a library still being read, a TV
        // that didn't answer), not ten minutes later.
        if complete && !all.isEmpty {
            sectionRead[place] = Date()
            ShelfStore.shared.keep(all, source: source, place: place)
        }
    }

    /// The rows as kept from last time, for this library, until it's read again.
    private func restoreSections() async {
        guard let c = client else { return }
        let source = c.sourceID
        if loadedHub != source {
            loadedHub = source; sectionTitles = [:]; sectionRead = [:]
            // Another TV's library: its error, what was hidden from its Continue Watching and its banner's page go too.
            error = nil
            removed = []
            page = 0
        }
        for place in ["movies", "shows"] where sectionTitles[place] == nil {
            guard let kept = await ShelfStore.shared.titles(source: source, place: place), !kept.isEmpty else { continue }
            await shelves.make(place: place, titles: kept, shown: Self.watchingIDs(showing, place: place))
            // Meanwhile read afresh, or the remote moved to another TV.
            guard client?.sourceID == source, sectionTitles[place] == nil else { return }
            sectionTitles[place] = kept
        }
    }

    /// The library's answer (Continue Watching), and its rows alongside. [forced]: the rows are read again even if they
    /// were read in the last ten minutes (the page pulled down).
    private func load(rows forced: Bool = false) async {
        guard let c = client else { error = TVError.notPaired.localizedDescription; return }
        let hubID = c.sourceID
        if loadedHub != hubID { loadedHub = hubID; sectionTitles = [:]; sectionRead = [:] }
        // The rows' titles are read alongside the home, not after it: the rows show a round trip sooner.
        async let rows: Void = loadSection(force: forced)
        do {
            let h = try await c.watchHome()
            // The remote moved to a TV with another library meanwhile: this answer is for the old one.
            guard client?.sourceID == hubID else { return }
            // A new Continue Watching: the rows under it worked out before it shows (it leaves its titles out of them).
            if h != home, let titles = sectionTitles[self.place] {
                await shelves.make(place: self.place, titles: titles, shown: Self.watchingIDs(h, place: self.place))
                guard client?.sourceID == hubID else { return }
            }
            // The Drive library read again, or TMDB's posters come in: its rows are read again too.
            let newer = hubID == "drive" && home != nil && h.updated != home?.updated
            // Asked again every minute and after every play: the page redraws only for an answer that's new (what was
            // taken off Continue Watching here comes back if the TV still has it, as it always did).
            let changed = h != home
            if changed || !removed.isEmpty {
                withAnimation(.smooth) {
                    if changed { home = h }
                    if !removed.isEmpty { removed = [] }
                }
            }
            if homeFrom != hubID { homeFrom = hubID }
            if error != nil { error = nil }
            Self.lastAnswer[answerKey(hubID)] = (at: Date(), home: h)
            await rows
            let place = self.place
            // A library that was still being read when the rows were asked for (a fresh install): asked again now.
            // (Not when they were just read afresh anyway.)
            if !forced && (newer || (h.state == "ready" && sectionRead[place] == nil)) { await loadSection(force: true) }
        } catch {
            if Task.isCancelled { return }
            // The rows still come: left unawaited, their read was cancelled with this one (the TV's Continue Watching
            // timing out while its library still answered), and pulling the page down couldn't read them either.
            await rows
            // What's shown stays (a blink in the Wi‑Fi isn't worth an empty page): this page's answer, the library the
            // app keeps from this TV, or the rows kept from last time. Only with nothing to show is it said why. (A
            // slow hub turned the kept library into "Can't Load the Library", though the page went on showing it.)
            if showing == nil {
                home = nil
                self.error = error.localizedDescription
            }
        }
    }

    private func loop() async {
        // Last time's rows at once (an app update keeps them), then read afresh behind them.
        await restoreSections()
        // Answered moments ago, before this page was left and come back to (the Mac builds it again each time Watch is
        // picked): that answer shows, and the next read waits until it's due. Reading again at once was a request and
        // a redraw at every visit. (The page showed the app's own copy meanwhile, older.)
        if let id = client?.sourceID, let last = Self.lastAnswer[answerKey(id)] {
            let since = Date().timeIntervalSince(last.at)
            if since >= 0 && since < 30 {
                if homeFrom != id || home == nil {
                    // Its rows worked out for its Continue Watching first (it leaves its titles out of them).
                    if let titles = sectionTitles[place] {
                        await shelves.make(place: place, titles: titles, shown: Self.watchingIDs(last.home, place: place))
                    }
                    guard client?.sourceID == id else { return }
                    home = last.home
                    homeFrom = id
                }
                // The Drive library is read at once all the same: it's on this device (no request to save), and it may
                // have changed meanwhile with no page there to hear it (a film stopped, the other devices' places came
                // in). An answer that's the same redraws nothing.
                if id != "drive" { try? await Task.sleep(nanoseconds: UInt64((30 - since) * 1_000_000_000)) }
            }
        }
        while !Task.isCancelled {
            await load()
            // Sooner while the library is still being read, or TMDB's posters are still coming in (Drive).
            let filling = (client as? DriveLibrary)?.isFilling == true
            try? await Task.sleep(nanoseconds: home?.state == "loading" ? 3_000_000_000 : filling ? 5_000_000_000 : 60_000_000_000)
        }
    }

    private func stateTitle(_ s: String) -> String {
        switch s {
        case "loading": return "Getting the Library Ready"
        case "empty": return "Nothing Here Yet"
        case "offline", "unreachable": return "Can’t Reach Google Drive"
        case "expired", "expiredEmpty": return "Google Drive’s Sign-In Ended"
        case "notSignedIn": return "Not Signed In"
        default: return "Set Up Google Drive"
        }
    }
    private func stateMessage(_ s: String, tv: String?, drive: Bool) -> String {
        let t = tv ?? "the TV"
        if drive {
            switch s {
            case "loading": return "Reading Movies and TV Shows from Google Drive."
            case "notSignedIn": return "Sign in to Google Drive in Settings → Watch."
            default: break
            }
        }
        switch s {
        case "empty": return "Make folders named Movies and TV Shows in Google Drive."
        case "expired", "expiredEmpty", "notSignedIn": return "Sign \(t) in again from Settings → TVs → \(t)."
        case "loading": return "\(t) is reading Movies and TV Shows."
        default: return "Add the Google Drive keys in Settings → Accounts → Google Drive."
        }
    }
}

/// Notices when what any TV plays (or whether it plays) changes, and says so a moment later: Continue Watching has
/// changed then too. A view of its own behind Watch: the TVs report every couple of seconds, and only this redraws.
private struct PlayingWatcher: View {
    @Environment(Fleet.self) private var fleet
    var changed: () async -> Void
    /// What it last saw (nothing to say the first time: the page reads the library as it opens anyway).
    @State private var last: String?

    var body: some View {
        let key = fleet.tvs.map { "\($0.id)|\($0.playing?.key ?? $0.playing?.title ?? "")|\($0.playing?.isPlaying == true)" }.joined(separator: ";")
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: key) {
                guard let before = last else { last = key; return }
                last = key
                guard before != key else { return }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                await changed()
            }
    }
}

/// Notices a film or episode played on this device stopping (`DriveLibrary.stoppedHere`), and the family's other
/// devices' places coming in to the Drive library (`DriveLibrary.syncedChanges`), and says which. A view of its own
/// behind Watch, as `PlayingWatcher` is: only it is drawn again for them.
private struct StoppedWatcher: View {
    var stopped: () -> Void
    var synced: () -> Void

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: DriveLibrary.shared.stoppedHere) { _, _ in stopped() }
            .onChange(of: DriveLibrary.shared.syncedChanges) { _, _ in synced() }
    }
}

struct TitleRef: Hashable, Identifiable { var id: String }

extension View {
    /// A title's page: on Apple TV its own page over the whole screen (Menu closes it), elsewhere a sheet. (The Mac's
    /// was a page on the window's stack for a few builds; a show's page couldn't be opened there, so it's the sheet
    /// again, as it always was.)
    @ViewBuilder func titleSheet<C: View>(_ item: Binding<TitleRef?>, @ViewBuilder content: @escaping (TitleRef) -> C) -> some View {
        #if os(tvOS)
        fullScreenCover(item: item) { content($0).presentationBackground(.clear) }
        #else
        sheet(item: item, content: content)
        #endif
    }
}

/// Codable: Apple TV keeps each library's open pages for its next launch (`TVMacRoot`).
struct LibraryRef: Hashable, Codable {
    var place: String
    /// Opened from a genre's row: the list filtered to it.
    var genre: String? = nil
    /// Opened from Recently Added or Top Rated: sorted that way.
    var sort: String? = nil
}

/// Opens a title's sheet from anywhere in Watch. Equal to any other from the same [page]: a page makes a new one each
/// time it's drawn, and a new closure each time redrew every tile that reads it (See All twice for each 60 titles it
/// loads). Each one a page makes does the same (it sets the page's own state), so a tile keeps the one it has.
struct OpenTitleAction: Equatable {
    var page: String
    var open: (String) -> Void
    func callAsFunction(_ id: String) { open(id) }
    static func == (a: Self, b: Self) -> Bool { a.page == b.page }
}
private struct OpenTitleKey: EnvironmentKey { static let defaultValue = OpenTitleAction(page: "") { _ in } }

/// Tells Watch the library changed here (marked watched, taken off Continue Watching), so it shows at once
/// instead of on its next round. [removed] is a Continue Watching key to hide straight away. Equal to any other from
/// the same [page], as `OpenTitleAction` is.
struct WatchChanged: Equatable {
    var page: String
    var changed: (String?) -> Void
    func callAsFunction(removed: String? = nil) { changed(removed) }
    static func == (a: Self, b: Self) -> Bool { a.page == b.page }
}
/// Outside Watch's own page (the Search tab on iPhone and iPad, See All on the Mac), a title marked watched or taken off
/// Continue Watching is told here (`WatchMarks`), and Watch reads its rows again. (It did nothing: Watch's rows kept the
/// old checkmark and the old Play for up to ten minutes.)
private struct WatchChangedKey: EnvironmentKey {
    static let defaultValue = WatchChanged(page: "") { key in Task { @MainActor in WatchMarks.shared.changed(key) } }
}

/// Titles marked watched (or taken off Continue Watching) on a page outside Watch's own: Watch hears each, whether
/// it's showing at the time or comes back to the screen after (`WatchView.marksChanged`).
@Observable @MainActor
final class WatchMarks {
    static let shared = WatchMarks()
    /// One more with each mark.
    private(set) var count = 0
    /// The last one taken off Continue Watching, if it was.
    private(set) var removed: String?

    func changed(_ key: String?) {
        removed = key
        count += 1
    }
}

/// How wide Watch's posters are: the Mac fits them to the window; elsewhere the usual 112 (Apple TV: its one size).
private struct PosterWidthKey: EnvironmentKey {
    #if os(tvOS)
    static let defaultValue: CGFloat = TVWatch.poster
    #else
    static let defaultValue: CGFloat = 112
    #endif
}

/// A poster's width in a page [width] points wide, so each row fills it: about [target] points each, as many as fit.
func fittedPosterWidth(_ width: CGFloat, target: CGFloat) -> CGFloat {
    let usable = max(300, width - 40), gap: CGFloat = 10
    let n = max(4, Int((usable + gap) / (target + gap)))
    return ((usable - gap * CGFloat(n - 1)) / CGFloat(n)).rounded(.down)
}

extension EnvironmentValues {
    var openTitle: OpenTitleAction {
        get { self[OpenTitleKey.self] }
        set { self[OpenTitleKey.self] = newValue }
    }
    var posterWidth: CGFloat {
        get { self[PosterWidthKey.self] }
        set { self[PosterWidthKey.self] = newValue }
    }
    var watchChanged: WatchChanged {
        get { self[WatchChangedKey.self] }
        set { self[WatchChangedKey.self] = newValue }
    }
}

#if !os(tvOS)
/// Watch's sizes on iPhone, iPad and the Mac, where the page is laid out as the Apple TV's: the banner the whole page,
/// its name, Play and Details at its lower left, and the first row over its foot. Apple TV's own sizes are for a
/// screen 1920 points across. These are the same shares of this page's width, never smaller than reads on a phone
/// and never larger than Apple TV's own. They are worked out from the page's size, so they follow a window as it's
/// resized and a phone as it turns.
struct WatchMetrics: Equatable, Sendable {
    /// The page's width; its height, from its very top (under the bars there) down to whatever covers its foot (a tab
    /// bar, what's playing); and how much the bars at its top and its foot cover.
    var width: CGFloat = 0
    var height: CGFloat = 0
    var top: CGFloat = 0
    var bottom: CGFloat = 0

    /// Apple TV's [tv] points, as this page's share of them.
    private func share(_ tv: CGFloat, least: CGFloat) -> CGFloat { min(tv, max(least, (width * tv / 1920).rounded())) }

    /// A poster's width (it's half as tall again) and a wide still's (16 by 9).
    var poster: CGFloat { share(250, least: 112) }
    var still: CGFloat { share(400, least: 220) }
    /// Between the tiles of a row, and from the page's edge to its words and its rows' first tiles.
    var gap: CGFloat { share(40, least: 10) }
    var side: CGFloat { share(100, least: 20) }
    /// Type: a row's heading; the banner's name, the line about it and its story; a tile's name and the line under it.
    var heading: CGFloat { share(38, least: 20) }
    var name: CGFloat { share(76, least: 30) }
    var line: CGFloat { share(26, least: 13) }
    var story: CGFloat { share(25, least: 13) }
    var tile: CGFloat { share(25, least: 13) }
    var tileLine: CGFloat { share(21, least: 11) }

    /// How tall the words under a tile are: its name on up to two lines and the line under it.
    var tileWords: CGFloat { (tile * 2.5 + tileLine * 1.3 + 2).rounded() }
    /// Between a row's heading and its tiles.
    var headingGap: CGFloat { max(10, (gap / 2).rounded()) }

    /// The banner's height: the whole page, down behind what covers its foot.
    var banner: CGFloat { height + bottom }
    /// Where the first row starts, from the top of the page: far enough up that all of it shows above the page's
    /// foot (a row of wide stills, or the taller row of posters), and never above the page's middle.
    /// [sideways]: an iPhone on its side (`WatchView.sideways`), which is too short for that: the banner's words ran up
    /// across Movies | TV Shows and under the title bar. There it starts lower, by just what they need, but never so
    /// low that its heading is off the page.
    func rowsTop(stills: Bool, sideways: CGFloat? = nil) -> CGFloat {
        let picture = stills ? still * 9 / 16 : poster * 1.5
        let row = heading * 1.25 + headingGap + picture + 8 + tileWords
        let usual = max((height * 0.4).rounded(), (height - row - 14).rounded())
        guard let sideways, width > height else { return usual }
        return max(usual, min(lowest, clearOfWords(sideways, withStory: storyFits(sideways: sideways))))
    }

    /// Whether the banner has room for a title's story: everywhere but on an iPhone on its side that's too short for it
    /// (what's playing over its tab bar, say), where the name, the line about it and the buttons go first.
    func storyFits(sideways: CGFloat?) -> Bool {
        guard let sideways, width > height else { return true }
        return clearOfWords(sideways, withStory: true) <= lowest
    }

    /// The lowest the first row can start with its heading still on the page.
    private var lowest: CGFloat { (height - heading * 1.25).rounded(.down) }

    /// Where the first row starts for the banner's words and buttons to show whole between Movies | TV Shows (32 points
    /// tall) and it, spaced as the banner has them (`Billboard`), the name on one line. [button]: their type's size.
    private func clearOfWords(_ button: CGFloat, withStory: Bool) -> CGFloat {
        let grow = min(1.7, max(1, line / 13))
        var words = name * 1.2 + max(3, (name * 0.1).rounded()) + line * 1.2
        if withStory { words += max(8, (name * 0.26).rounded()) + story * 2.4 + (story * 0.18).rounded() }
        words += max(14, (name * 0.38).rounded())
        words += (button * grow).rounded() * 1.2 + (10 * grow).rounded() * 2
        let picker = max(top, 59) + 8 + 32
        return (picker + 8 + words + max(16, (heading * 0.9).rounded())).rounded(.up)
    }
}

private struct WatchMetricsKey: EnvironmentKey { static let defaultValue: WatchMetrics? = nil }
extension EnvironmentValues {
    /// On Watch's own page (not in its lists or its search): the page's sizes, for its rows and tiles.
    var watchMetrics: WatchMetrics? {
        get { self[WatchMetricsKey.self] }
        set { self[WatchMetricsKey.self] = newValue }
    }
}
#endif

#if !os(tvOS)
/// iPhone, iPad and the Mac: what gives Watch's page the Apple TV's shape. It runs up under the bars at its top (the
/// Mac window's toolbar, the phone's title bar), and says its size, for everything on it: the sizes follow a window
/// as it's resized and a phone as it turns. On iPhone and iPad it's the dark room the Apple TV's is, over the app's
/// blues, whatever the device's own appearance: the banner's shade and the rows over its foot are drawn for that.
private struct WatchPageShape: ViewModifier {
    @Binding var metrics: WatchMetrics
    /// An iPhone on its side (`WatchView.sideways`).
    var sideways: CGFloat?
    /// The page's height without the bars at its top (what's left under them).
    @State private var under: CGFloat = 0
    #if os(iOS)
    /// The page has moved far enough for its rows to have come up to the bars at its top (the banner has gone by).
    @State private var rowsUp = false
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        // How far the page moves before its first row reaches the bars at its top.
        let reach = max(60, metrics.rowsTop(stills: false, sideways: sideways) - metrics.top - 12)
        #endif
        return content
            #if os(iOS)
            .onScrollGeometryChange(for: Bool.self, of: { g in g.contentOffset.y + g.contentInsets.top > reach }) { _, up in
                rowsUp = up
            }
            #endif
            // The page itself, measured where it runs under the bars at its top: its whole height. (Measured outside
            // that, it came without them: the banner stopped short of the page's foot, and everything on it sat that
            // much too high.)
            .onGeometryChange(for: WatchMetrics.self, of: { g in
                WatchMetrics(width: g.size.width.rounded(), height: g.size.height.rounded(),
                             top: 0, bottom: g.safeAreaInsets.bottom.rounded())
            }) { whole in
                var m = whole
                m.top = under > 0 ? max(0, whole.height - under) : 0
                metrics = m
            }
            .ignoresSafeArea(.container, edges: .top)
            // What the bars at its top cover: the difference from its height under them.
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height.rounded() }) { h in
                under = h
                if metrics.height > 0 { metrics.top = max(0, metrics.height - h) }
            }
            #if os(iOS)
            // iPhone and iPad: the banner's picture runs clear up to the top of the screen, behind the clock and the
            // TV's name. (iOS fades whatever scrolls under the bars at a page's top into the page behind it: a band
            // of the app's blue across the banner's top.) Once the rows have come up to the bars it does again, so
            // they read under the clock.
            .scrollEdgeEffectHidden(!rowsUp, for: .top)
            .toolbarBackgroundVisibility(rowsUp ? .automatic : .hidden, for: .navigationBar)
            .background { IconBackdrop() }
            .environment(\.colorScheme, .dark)
            #endif
    }
}
#endif

#if os(tvOS)
/// Apple TV's sizes for Watch, in points on its 1920 by 1080 screen (read from across the room), as the TV app's own.
enum TVWatch {
    /// A poster: 250 by 375. Six across, the seventh showing at the edge.
    static let poster: CGFloat = 250
    /// A wide picture (Continue Watching, an episode, a collection's film): 400 by 225. Four across, the fifth showing.
    static let still: CGFloat = 400
    /// Between the tiles of a row.
    static let gap: CGFloat = 40
    /// A row's heading.
    static let heading = Font.system(size: 38, weight: .bold)
    /// Where the first row under the banner starts (its heading's top, from the top of the screen): low, so the
    /// banner's picture is what the page shows, its name, Play and Details near the foot of the screen, and the first
    /// row's name with about the upper half of its tiles under them. The remote coming down onto the row brings it up
    /// whole. (The row used to start in the middle of the screen, all of it showing, over half the banner.) A row of
    /// stills, or the taller row of posters.
    static let stillsTop: CGFloat = 870
    static let postersTop: CGFloat = 830
    /// How tall the words under a Continue Watching still are: a name on up to two lines, and the line under it.
    static let continueWords: CGFloat = 106
    /// On a title's page: how tall the words under a still are (an episode's number, name and story; a film's name),
    /// the room over the stills for the one under the remote to lift into, and how tall the shelf is with both.
    static let episodeWords: CGFloat = 136
    static let filmWords: CGFloat = 70
    static let shelfLift: CGFloat = 20
    static func shelfHeight(words: CGFloat) -> CGFloat { shelfLift + still * 9 / 16 + 16 + words }
}

/// Apple TV draws posters and stills two or three times the size a phone does, on a screen up to 4K: TMDB's larger
/// copy of each (a poster 500 across in place of 342, a still 780 in place of 300). Any other picture is left as it is.
private func tvLarge(_ url: URL?) -> URL? {
    guard let url, url.host == "image.tmdb.org" else { return url }
    let address = url.absoluteString
    for (small, large) in [("/t/p/w342/", "/t/p/w500/"), ("/t/p/w300/", "/t/p/w780/")] where address.contains(small) {
        return URL(string: address.replacingOccurrences(of: small, with: large)) ?? url
    }
    return url
}

/// Apple TV: how far a still's film or episode has got, across the foot of the still (shaded, so it reads over any
/// picture).
private struct TVProgressFoot: View {
    var progress: Double

    var body: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom).frame(height: 72)
            Capsule().fill(.white.opacity(0.3)).frame(height: 6)
                .overlay(alignment: .leading) { GeometryReader { g in Capsule().fill(.white).frame(width: g.size.width * progress) } }
                .padding(.horizontal, 20).padding(.bottom, 16)
        }
    }
}

/// Apple TV: Watch's own scrolling, for its banner. Moving back up to Play from the rows left the page where it was
/// (Play was already on screen, so nothing scrolled): the banner cut off and dimmed.
private struct WatchScrollerKey: EnvironmentKey { static let defaultValue: ScrollViewProxy? = nil }
extension EnvironmentValues {
    var watchScroller: ScrollViewProxy? {
        get { self[WatchScrollerKey.self] }
        set { self[WatchScrollerKey.self] = newValue }
    }
}

/// Hands Watch's scrolling to what's on the page (around its scroll view).
private struct WatchScrollReader: ViewModifier {
    /// The top of the page (the banner).
    static let top = "watch.top"

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in content.environment(\.watchScroller, proxy) }
    }
}
#endif

/// The featured titles, one card at a time, swiping.
struct Billboard: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.openTitle) private var openTitle
    var titles: [Title]
    @Binding var page: Int
    /// The TV the library is from (Watch works it out once for every picture on the page).
    var client: (any WatchSource)?
    #if os(tvOS)
    /// Apple TV: where the first row under the banner starts, from the top of the screen. The banner's words and
    /// buttons sit just above it.
    var rowsTop: CGFloat = TVWatch.stillsTop
    #else
    /// iPhone, iPad and the Mac: the page's sizes, and where the first row under the banner starts, from the top of
    /// the page. The banner's words and buttons sit just above it.
    var metrics = WatchMetrics()
    var rowsTop: CGFloat = 0
    /// An iPhone on its side (`WatchView.sideways`): the name on one line, and the story only where there's room.
    var sideways: CGFloat?
    #endif
    /// A title's page is open over it, or the page has moved down until it faded away: it doesn't turn (nor fetch
    /// the next title's picture) until it shows again.
    var paused = false
    /// What each featured title is about (the wide banner shows it), read once each.
    @State private var overviews: [String: String] = [:]
    #if os(iOS) || os(tvOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var width: CGFloat = 0
    #endif
    #if os(iOS)
    /// VoiceOver or Reduce Motion on: the banner doesn't turn by itself (a swipe still turns it).
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif
    #if !os(tvOS)
    /// The pointer is on Play or Details: the banner stays on this title meanwhile (the next would come under it).
    @State private var hovering = false
    /// When the banner last turned by itself, and from which title: a press in the moment after it was made for that
    /// one, before the next could be seen (`meant`).
    @State private var turned: (from: String, at: Date)?
    #endif
    #if os(tvOS)
    /// Play or Details picked with the remote: the banner stays on this title (moving on would take the focus away).
    @FocusState private var focusedButton: String?
    /// Watch's scrolling (see `tvButtons`).
    @Environment(\.watchScroller) private var scroller
    #endif

    var body: some View {
        pages
            .overlay(alignment: .bottomTrailing) { dots }
            .frame(maxWidth: .infinity)
            // A shorter list after a refresh: never a page that isn't there.
            .onChange(of: titles.count) { _, n in if page >= n { page = 0 } }
    }

    #if os(tvOS)
    /// Apple TV: the whole screen, edge to edge, as the TV app's own banner: one title at a time that moves on by
    /// itself, its picture behind, its words and Play and Details over the lower left, just above the first row, which
    /// sits over the banner's foot (`rowsTop`) so that all of it shows.
    private var pages: some View {
        ZStack(alignment: .bottomLeading) {
            if let t = titles[safe: page] ?? titles.first {
                tvPicture(t).id(t.id).transition(.opacity)
            }
            // The same for every title, so they stay while the picture changes under them.
            tvScrims.zIndex(1)
            if let t = titles[safe: page] ?? titles.first {
                VStack(alignment: .leading, spacing: 22) {
                    tvWords(t).id(t.id).transition(.opacity)
                    // Play and Details: one pair that stays while the picture and the words over them change.
                    tvButtons(t)
                }
                // In line with the rows' tiles, and clear of the first row's heading.
                .padding(.leading, 100).padding(.trailing, 90).padding(.bottom, 1080 - rowsTop + 40)
                .zIndex(2)
            }
        }
        .frame(height: 1080)
        .frame(maxWidth: .infinity)
        .ignoresSafeArea(edges: [.top, .horizontal])
        .task(id: "\(page)|\(paused)") {
            // Not while it can't be seen: it turns again once it shows.
            guard !paused else { return }
            // The next title's picture made ready meanwhile (it fills the screen), so it fades in whole instead of as a
            // grey placeholder its picture then fades into.
            if titles.count > 1, let next = titles[safe: (page + 1) % titles.count],
               let art = client?.artURL(next.backdrop ?? next.poster), ImageStore.shared.cached(art, maxPixel: 2400) == nil {
                Task(priority: .utility) { _ = await ImageStore.shared.image(art, maxPixel: 2400) }
            }
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            // Not while its Play or Details has the focus: the next title would take it away, and Down would stop working.
            while !Task.isCancelled && focusedButton != nil { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            guard !Task.isCancelled, titles.count > 1 else { return }
            withAnimation(.easeInOut(duration: 0.7)) { page = (page + 1) % titles.count }
        }
    }
    #else
    /// iPhone, iPad and the Mac: the banner as the Apple TV's. One title at a time that moves on by itself (a swipe
    /// turns it on iPhone and iPad, the dots pick one on the Mac): its picture the whole page; its name, the line
    /// about it, its story and Play and Details over the lower left, just above the first row, which sits over the
    /// banner's foot (`rowsTop`) so that all of it shows. Its sizes are the page's (`WatchMetrics`), so it follows a
    /// window as it's resized. (It was a card across the top of the page.)
    private var pages: some View {
        let m = metrics
        let t = titles[safe: page] ?? titles.first
        return ZStack(alignment: .bottomLeading) {
            if let t { cinemaPicture(t).id(t.id).transition(.opacity) }
            // The same for every title, so they stay while the picture changes under them.
            cinemaScrims.zIndex(1)
            if let t {
                // A click on the picture opens the title's page (above the rows only: under them it's theirs).
                Color.clear.contentShape(Rectangle())
                    .frame(height: max(0, rowsTop))
                    .frame(maxHeight: .infinity, alignment: .top)
                    .onTapGesture { open(t) }
                    .contextMenu { TitleMenu(title: t) }
                    .zIndex(2)
                VStack(alignment: .leading, spacing: max(14, (m.name * 0.38).rounded())) {
                    cinemaWords(t).id(t.id).transition(.opacity)
                    // Play and Details: one pair that stays while the picture and the words over them change.
                    cinemaButtons(t)
                }
                // In line with the rows' tiles, and clear of the first row's heading.
                .padding(.horizontal, m.side)
                .padding(.bottom, m.banner - rowsTop + max(16, (m.heading * 0.9).rounded()))
                .zIndex(3)
            }
        }
        .frame(height: m.banner)
        .frame(maxWidth: .infinity)
        .clipped()
        #if os(iOS)
        // A swipe across the banner turns it (the page still scrolls under the same finger).
        .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { v in
            guard titles.count > 1, abs(v.translation.width) > abs(v.translation.height) * 1.5 else { return }
            turned = nil
            withAnimation(.easeInOut(duration: 0.5)) {
                page = (page + (v.translation.width < 0 ? 1 : titles.count - 1)) % titles.count
            }
        })
        #endif
        // (A title's page opened from its buttons covers them: the pointer is no longer on them when it closes.)
        .onChange(of: paused) { _, now in if now { hovering = false } }
        .task(id: "\(page)|\(holdsStill)|\(paused)") {
            // Not while it can't be seen: it turns again once it shows.
            guard !paused else { return }
            // The next title's picture made ready meanwhile (it fills the page), so it fades in whole instead of as a
            // grey placeholder its picture then fades into.
            if titles.count > 1, let next = titles[safe: (page + 1) % titles.count],
               let art = cinemaArt(next), ImageStore.shared.cached(art, maxPixel: 2400) == nil {
                Task(priority: .utility) { _ = await ImageStore.shared.image(art, maxPixel: 2400) }
            }
            // Not with VoiceOver on (it would change under the finger reading it) or Reduce Motion: then only a
            // swipe turns it.
            guard !holdsStill else { return }
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            // Not while the pointer is on Play or Details: the next title would come under it, and the click meant
            // for this one would play or open that one.
            while !Task.isCancelled && hovering { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            guard !Task.isCancelled, titles.count > 1 else { return }
            if let shown = titles[safe: page] { turned = (from: shown.id, at: Date()) }
            withAnimation(.easeInOut(duration: 0.7)) { page = (page + 1) % titles.count }
        }
    }

    /// The title a press of Play or Details on [t] was made for: the one the banner turned from by itself in the
    /// moment before (under a second: the press was on its way before the next title could be seen), else [t].
    private func meant(_ t: Title) -> Title {
        guard let turned, Date().timeIntervalSince(turned.at) < 0.8, turned.from != t.id,
              let before = titles.first(where: { $0.id == turned.from }) else { return t }
        return before
    }

    /// The banner doesn't turn by itself: VoiceOver or Reduce Motion is on (iPhone and iPad).
    private var holdsStill: Bool {
        #if os(iOS)
        return voiceOver || reduceMotion
        #else
        return false
        #endif
    }
    #endif

    #if os(tvOS)
    /// Apple TV: the title's picture, filling the screen.
    private func tvPicture(_ t: Title) -> some View {
        Color.clear.overlay { Artwork(url: client?.artURL(t.backdrop ?? t.poster), maxPixel: 2400) }.clipped()
    }

    /// Apple TV: over the picture, the system's material rising from its foot (whole behind the rows that sit over it,
    /// thinning out above the first row's heading, as the TV app's banner has it, so the rows' names read over any
    /// picture), and a shade from the left for the words.
    private var tvScrims: some View {
        // How far up the screen the first row starts, from the bottom (0 to 1).
        let rows = (1080 - rowsTop) / 1080
        // The material only as tall as it can be seen (and 160 points above that, so its blur's own edge is where it's
        // already gone), its fade the same on screen: it was the whole screen, more than half of it masked away, all of
        // it blurred again on every frame the banner moved (down to the rows, back up to Play) or changed.
        let tall = min(1, rows + 0.37)
        return ZStack {
            Rectangle().fill(.regularMaterial)
                .mask {
                    LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: rows / tall),
                                           .init(color: .black.opacity(0.35), location: (rows + 0.1) / tall),
                                           .init(color: .clear, location: (rows + 0.22) / tall)],
                                   startPoint: .bottom, endPoint: .top)
                }
                .frame(height: 1080 * tall)
                .frame(maxHeight: .infinity, alignment: .bottom)
            LinearGradient(stops: [.init(color: .black.opacity(0.7), location: 0), .init(color: .black.opacity(0.25), location: 0.5),
                                   .init(color: .clear, location: 0.8)], startPoint: .leading, endPoint: .trailing)
        }
    }

    /// Apple TV: the words over the picture's lower left, as the TV app does: the name large, what it is, what it's
    /// about.
    private func tvWords(_ t: Title) -> some View {
        // The same name over a row of posters as over the stills: with the rows this low there's room for it. (Only a
        // row that starts high on the screen gets the smaller name on one line.)
        let compact = rowsTop < 700
        return VStack(alignment: .leading, spacing: 14) {
            Text(t.title)
                .font(.system(size: compact ? 60 : 76, weight: .heavy))
                .foregroundStyle(.white)
                .lineLimit(compact ? 1 : 2)
                .minimumScaleFactor(0.6)
                .shadow(color: .black.opacity(0.5), radius: 12)
            Text(meta(t)).font(.system(size: 26, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
            if let o = overviews[t.id], !o.isEmpty {
                Text(o)
                    .font(.system(size: 25, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(2)
                    .frame(maxWidth: 820, alignment: .leading)
                    .transition(.opacity)
            }
        }
        .task(id: t.id) { await overview(t) }
    }

    /// Apple TV: Play and Details, under the words. One pair for every title: buttons that were part of each title's
    /// own card were rebuilt whenever the title changed, and the one the remote was on lost the focus, which then
    /// landed anywhere (the sidebar too).
    private func tvButtons(_ t: Title) -> some View {
        HStack(spacing: 22) {
            if let p = t.play {
                CapsuleButton(title: p.label ?? "Play", symbol: "play.fill") { PlayRouter.start(p, fleet: fleet) }
                    .focused($focusedButton, equals: "play")
            }
            CapsuleButton(title: "Details", symbol: nil, prominent: false) { open(t) }
                .focused($focusedButton, equals: "details")
        }
        // A section across the screen: Up from the first row always lands here, on Play.
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
        .defaultFocus($focusedButton, t.play != nil ? "play" : "details", priority: .userInitiated)
        // Back on Play or Details (up from the rows): the page goes back to its top, the banner whole again. By itself
        // it stayed where it was, as the buttons were already on screen. (Only on reaching these two, and only to the
        // top, where they stay in view: the page never chases the focus.)
        .onChange(of: focusedButton) { _, now in
            guard now != nil, let scroller else { return }
            withAnimation(.smooth(duration: 0.3)) { scroller.scrollTo(WatchScrollReader.top, anchor: .top) }
        }
        // Play/Pause on the remote plays it from either button, as the TV app's banner does (one with nothing to play
        // yet, a show not started, opens its page, as the key does on its poster in a row: it did nothing).
        .onPlayPauseCommand {
            #if os(tvOS)
            // A camera alert's card is up: the button opens its camera (the card says so).
            if TVAlerts.shared.takePlayPause() { return }
            #endif
            guard let p = t.play else { open(t); return }
            PlayRouter.start(p, fleet: fleet)
        }
    }
    #else
    /// iPhone, iPad and the Mac: the picture a title's banner shows. On a page taller than it's wide (a phone held
    /// upright) its poster, which is that shape; otherwise its wide picture.
    private func cinemaArt(_ t: Title) -> URL? {
        #if os(iOS)
        // iPhone and iPad: the poster's full-size copy (the one its tiles show is 342 points across, soft at this size).
        if showsPoster(t) { return fullSize(client?.artURL(t.poster)) }
        #endif
        let upright = metrics.height > metrics.width * 1.15
        return client?.artURL(upright ? (t.poster ?? t.backdrop) : (t.backdrop ?? t.poster))
    }

    /// The title's picture, filling the page.
    @ViewBuilder private func cinemaPicture(_ t: Title) -> some View {
        #if os(iOS)
        if showsPoster(t) {
            posterPicture(t)
        } else {
            Color.clear.overlay { Artwork(url: cinemaArt(t), maxPixel: 2400) }.clipped()
        }
        #else
        Color.clear.overlay { Artwork(url: cinemaArt(t), maxPixel: 2400) }.clipped()
        #endif
    }

    #if os(iOS)
    /// iPhone and iPad held upright: the banner shows the title's poster (when it has one).
    private func showsPoster(_ t: Title) -> Bool {
        metrics.height > metrics.width * 1.15 && t.poster != nil
    }

    /// TMDB's full-size copy of a picture it also has small copies of. Any other picture is left as it is.
    private func fullSize(_ url: URL?) -> URL? {
        guard let url, url.host == "image.tmdb.org" else { return url }
        let address = url.absoluteString
        for small in ["/t/p/w154/", "/t/p/w185/", "/t/p/w342/", "/t/p/w500/", "/t/p/w780/"] where address.contains(small) {
            return URL(string: address.replacingOccurrences(of: small, with: "/t/p/original/")) ?? url
        }
        return url
    }

    /// iPhone and iPad held upright: the title's poster, whole across the page's width, from just under the bars at
    /// the page's top (so nothing of it is behind the clock and the TV's name). It was enlarged to the page's height:
    /// its sides cut off, its top behind the bars, and soft, as it was the small copy its tiles show. Above it, behind
    /// the bars, its top edge carries on softly (mirrored and stretched, so only its top edge's colours, not what's
    /// in the picture); under everything, a soft copy of it fills the page, for the rows to sit on.
    private func posterPicture(_ t: Title) -> some View {
        let w = metrics.width, h = (w * 1.5).rounded(), top = metrics.top
        let small = client?.artURL(t.poster)
        return Color.clear
            .overlay { BlurredArtwork(url: small, radius: 30, opaque: true, maxPixel: 256) }
            .overlay(alignment: .top) {
                BlurredArtwork(url: small, radius: 20, opaque: true, maxPixel: 256)
                    .frame(width: w, height: h)
                    .scaleEffect(x: 1, y: -3, anchor: .top)
                    .offset(y: top)
            }
            .overlay(alignment: .top) {
                // The copy its tiles show at once (it's kept), then its full-size copy over that as it arrives (and
                // nothing over it if that one can't be had: the copy it has stays).
                Color.clear.frame(width: w, height: h)
                    .overlay { Artwork(url: small, maxPixel: 512) }
                    .overlay { CachedImage(url: cinemaArt(t), maxPixel: 2400) { Color.clear } failure: { Color.clear } }
                    .clipped()
                    .offset(y: top)
            }
            .clipped()
    }
    #endif

    /// Over the picture, as the Apple TV's banner has them: the system's material rising from its foot (whole behind
    /// the rows that sit over it, thinning out above the first row's heading, so the rows' names read over any
    /// picture), and a shade from the left for the words.
    private var cinemaScrims: some View {
        // How far up the page the first row starts, from the bottom (0 to 1).
        let rows = metrics.banner > 0 ? max(0.1, min(0.7, (metrics.banner - rowsTop) / metrics.banner)) : 0.4
        return ZStack {
            Rectangle().fill(.regularMaterial)
                .mask {
                    LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: rows),
                                           .init(color: .black.opacity(0.35), location: rows + 0.1),
                                           .init(color: .clear, location: rows + 0.22)],
                                   startPoint: .bottom, endPoint: .top)
                }
            LinearGradient(stops: [.init(color: .black.opacity(0.7), location: 0), .init(color: .black.opacity(0.25), location: 0.5),
                                   .init(color: .clear, location: 0.8)], startPoint: .leading, endPoint: .trailing)
        }
        .allowsHitTesting(false)
    }

    /// The words over the picture's lower left, as the Apple TV's: the name large, what it is, what it's about.
    private func cinemaWords(_ t: Title) -> some View {
        let m = metrics
        return VStack(alignment: .leading, spacing: 0) {
            Text(t.title)
                .font(.system(size: m.name, weight: .heavy))
                .foregroundStyle(.white)
                .lineLimit(sideways == nil ? 2 : 1)
                .minimumScaleFactor(0.6)
                .shadow(color: .black.opacity(0.5), radius: 12)
            // What it is, close under its name (type that large has room of its own under it); then its story, which
            // looks as far under that as that does under the name, with a little more room between its two lines.
            Text(meta(t)).font(.system(size: m.line, weight: .semibold)).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
                .padding(.top, max(3, (m.name * 0.1).rounded()))
            if m.storyFits(sideways: sideways), let o = overviews[t.id], !o.isEmpty {
                Text(o)
                    .font(.system(size: m.story, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineSpacing((m.story * 0.18).rounded())
                    .lineLimit(2)
                    .frame(maxWidth: max(280, m.width * 0.43), alignment: .leading)
                    .padding(.top, max(8, (m.name * 0.26).rounded()))
                    .transition(.opacity)
            }
        }
        .task(id: t.id) { await overview(t) }
        // (A click on the words goes through to the picture, which opens the title's page.)
        .allowsHitTesting(false)
    }

    /// The size of the type on the banner's buttons before the page's share of it: the app's capsule buttons' own
    /// (on iPhone and iPad it follows the text size the device is set to, as theirs does).
    #if os(iOS)
    @ScaledMetric(relativeTo: .subheadline) private var buttonType: CGFloat = 15
    #else
    private var buttonType: CGFloat { 11 }
    #endif

    /// Play and Details, under the words: larger on a larger page.
    private func cinemaButtons(_ t: Title) -> some View {
        let grow = min(1.7, max(1, metrics.line / 13))
        return HStack(spacing: (10 * grow).rounded()) {
            if t.play != nil {
                cinemaButton(t.play?.label ?? "Play", symbol: "play.fill", prominent: true, grow: grow) {
                    // (Pressed as the banner turned: the title it was pressed for, `meant`. A show not started there has
                    // no Play: its page.)
                    let chosen = meant(t)
                    if let p = chosen.play { PlayRouter.start(p, fleet: fleet) } else { open(chosen) }
                }
            }
            cinemaButton("Details", symbol: nil, prominent: false, grow: grow) { open(meant(t)) }
        }
        .onHover { hovering = $0 }
    }

    /// One of the banner's buttons: the app's capsule button (`CapsuleButton`), drawn at the page's size. (It was the
    /// small one scaled up afterwards, which took no more room for that: it grew upwards, into the story above it.)
    private func cinemaButton(_ title: String, symbol: String?, prominent: Bool, grow: CGFloat,
                              action: @escaping () -> Void) -> some View {
        let size = (buttonType * grow).rounded()
        return Button(action: action) {
            HStack(spacing: (6 * grow).rounded()) {
                if let symbol { Image(systemName: symbol).font(.system(size: size, weight: .bold)) }
                Text(title).font(.system(size: size, weight: .semibold)).lineLimit(1)
            }
            .fixedSize()
            .padding(.horizontal, (18 * grow).rounded()).padding(.vertical, (10 * grow).rounded())
            .foregroundStyle(prominent ? Color.black : .white)
            .background { if prominent { Capsule().fill(.white) } }
            .modifier(SecondaryGlass(on: !prominent))
            #if os(iOS)
            // The whole capsule takes the touch, and iPad's pointer lights up the capsule itself.
            .contentShape(Capsule())
            .contentShape(.hoverEffect, Capsule())
            #endif
        }
        .buttonStyle(PressScale(scale: 0.95))
    }
    #endif

    /// The title's story, from the details kept from an earlier look or read now.
    private func overview(_ t: Title) async {
        guard overviews[t.id] == nil, let c = client else { return }
        if let kept = TitleCache.shared.details(hub: c.sourceID, id: t.id)?.overview {
            overviews[t.id] = kept
            return
        }
        // The Drive library has each story already: no need to read the whole title (its seasons, TMDB's details).
        if let drive = c as? DriveLibrary, let kept = drive.overview(t.id), !kept.isEmpty {
            overviews[t.id] = kept
            return
        }
        guard let d = try? await c.title(t.id) else { return }
        TitleCache.shared.keep(d, hub: c.sourceID, id: t.id)
        withAnimation(.easeOut(duration: 0.3)) { overviews[t.id] = d.overview ?? "" }
    }

    private var dots: some View {
        HStack(spacing: 5) {
            ForEach(titles.indices, id: \.self) { i in
                #if os(macOS)
                Button {
                    turned = nil
                    withAnimation(.smooth(duration: 0.4)) { page = i }
                } label: {
                    Circle().fill(.white.opacity(i == page ? 0.95 : 0.4)).frame(width: 7, height: 7)
                        .padding(3).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(titles[i].title)
                #else
                Circle().fill(.white.opacity(i == page ? 0.95 : 0.4)).frame(width: 6, height: 6)
                #endif
            }
        }
        // Level with Play and Details, at the other side.
        #if os(tvOS)
        .padding(.trailing, 90).padding(.bottom, 1080 - rowsTop + 66)
        #else
        .padding(.trailing, metrics.side).padding(.bottom, metrics.banner - rowsTop + max(22, metrics.heading))
        #endif
        .animation(.snappy, value: page)
    }

    /// Its sheet, with this card's picture and name at the top while the rest loads.
    private func open(_ t: Title) {
        TitleCache.shared.opening(t)
        openTitle(t.id)
    }

    private func meta(_ t: Title) -> String {
        var m: [String] = []
        if let g = t.genres, !g.isEmpty { m.append(g.prefix(2).joined(separator: ", ")) }
        if let r = t.rating { m.append(String(format: "★ %.1f", r)) }
        return m.joined(separator: " · ")
    }
}

#if os(tvOS)
/// The last tile of a row on Apple TV: it opens everything in the row (what the row's name did, as a button the
/// remote had to pass on every row).
private struct SeeAllTile: View {
    var all: LibraryRef
    var body: some View {
        NavigationLink(value: all) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.white.opacity(0.08))
                .frame(width: TVWatch.poster, height: TVWatch.poster * 1.5)
                .overlay { Text("See All").font(.system(size: 30, weight: .semibold)) }
        }
        .buttonStyle(.card)
    }
}
#endif

/// A heading and a row of tiles that scrolls sideways.
struct ShelfRow<Content: View>: View {
    var title: String
    var all: LibraryRef?
    @ViewBuilder var content: Content
    init(_ title: String, all: LibraryRef? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.all = all; self.content = content()
    }
    #if !os(tvOS)
    /// On Watch's own page (iPhone, iPad, the Mac): the page's sizes, which the row's follow. Its lists and search
    /// have none, and keep their own.
    @Environment(\.watchMetrics) private var metrics
    #endif
    /// The name's size. (Apple TV: 38 points, as the TV app's rows. The phone's style is 57 points on a TV.)
    private var titleFont: Font {
        #if os(tvOS)
        return TVWatch.heading
        #else
        return metrics.map { Font.system(size: $0.heading, weight: .bold) } ?? Font.title2.bold()
        #endif
    }
    private var chevronFont: Font {
        #if os(tvOS)
        return .system(size: 26, weight: .bold)
        #else
        return metrics.map { Font.system(size: ($0.heading * 0.68).rounded(), weight: .bold) } ?? Font.headline.weight(.bold)
        #endif
    }
    /// Between its tiles; from the page's edge to its heading and its first tile; between its heading and its tiles.
    private var gap: CGFloat {
        #if os(tvOS)
        return TVWatch.gap
        #else
        return metrics?.gap ?? 10
        #endif
    }
    private var inset: CGFloat {
        #if os(tvOS)
        return 20
        #else
        return metrics?.side ?? 20
        #endif
    }
    private var headingGap: CGFloat {
        #if os(tvOS)
        return 10
        #else
        return metrics?.headingGap ?? 10
        #endif
    }
    /// The shelf's name, with a chevron when it opens everything in it.
    private var heading: some View {
        HStack(spacing: 4) {
            Text(title).font(titleFont)
            Image(systemName: "chevron.right").font(chevronFont).foregroundStyle(.secondary)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: headingGap) {
            Group {
                #if os(tvOS)
                // Apple TV: the row's name is only its name. As a button the remote stopped on every one of them on
                // the way down the page, a press each before it reached a film. The row's last tile opens everything
                // in it instead (`SeeAllTile`).
                Text(title).font(titleFont)
                #else
                if let all {
                    #if os(macOS)
                    // On the Mac's own page stack, so Woodruff's Back button returns from it.
                    PageLink(title) { LibraryGrid(place: all.place, genre: all.genre, sort: all.sort ?? "az") } label: { heading }
                        .buttonStyle(.plain)
                    #else
                    NavigationLink(value: all) { heading }
                        .buttonStyle(.plain)
                    #endif
                } else {
                    Text(title).font(titleFont)
                }
                #endif
            }
            .padding(.horizontal, inset)
            ScrollView(.horizontal) {
                #if os(tvOS)
                FirstFocusRow(spacing: TVWatch.gap, alignment: .top) {
                    content
                    if let all { SeeAllTile(all: all) }
                }
                    .scrollTargetLayout()
                    .padding(.horizontal, 20)
                    .padding(.vertical, 30)
                #else
                LazyHStack(alignment: .top, spacing: gap) { content }
                    .scrollTargetLayout()
                    .padding(.horizontal, inset)
                #endif
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
            #if os(tvOS)
            .scrollClipDisabled()
            // The whole width is the row's, so Up and Down reach it from anywhere above or below, even when it's
            // only a poster or two (from the right of a longer row, the remote passed it by or stopped).
            .focusSection()
            #endif
        }
    }
}

struct PosterTile: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.openTitle) private var openTitle
    @Environment(\.zoomNamespace) private var zoom
    @Environment(\.posterWidth) private var fitted
    var title: Title
    /// A width of its own (a grid's), else Watch's (fitted to the window on the Mac).
    var fixedWidth: CGFloat?
    private var width: CGFloat { fixedWidth ?? fitted }
    /// The poster's address as the page worked it out (.none: the tile asks the fleet itself).
    private var given: URL??

    /// A tile whose page has its poster's address already (Watch, Movies and TV Shows, Search): it never looks at the
    /// fleet, so the TVs reporting doesn't redraw it.
    init(title: Title, width: CGFloat? = nil, poster: URL?) {
        self.title = title
        self.fixedWidth = width
        self.given = .some(poster)
    }

    init(title: Title, width: CGFloat? = nil) {
        self.title = title
        self.fixedWidth = width
        self.given = .none
    }

    private var poster: URL? {
        if let given { return given }
        return WatchSources.current(fleet)?.artURL(title.poster)
    }

    var body: some View {
        #if os(tvOS)
        tvLockup
        #else
        Button {
            TitleCache.shared.opening(title)
            openTitle(title.id)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Color.clear.frame(width: width, height: width * 1.5)
                    .overlay { Artwork(url: poster, maxPixel: 512) }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .zoomSource(title.id, zoom)
                    .overlay(alignment: .topTrailing) {
                        if title.watched == true {
                            Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.5)).padding(6)
                        }
                    }
                    .background { PosterShadow() }
                VStack(alignment: .leading, spacing: 1) {
                    // On Watch's own page: its name on up to two lines (room kept for both, so a row's tiles are
                    // all one height), in the page's sizes, as the Apple TV's. Elsewhere, one line as before.
                    Text(title.title)
                        .font(metrics.map { Font.system(size: $0.tile, weight: .semibold) } ?? Font.footnote.weight(.semibold))
                        .lineLimit(metrics == nil ? 1 : 2, reservesSpace: metrics != nil)
                        .multilineTextAlignment(.leading)
                    if let caption = title.caption {
                        Text(caption).font(metrics.map { Font.system(size: $0.tileLine) } ?? Font.caption)
                            .foregroundStyle(Color.accentColor).lineLimit(1)
                    }
                }
                .frame(width: width, alignment: .leading)
            }
        }
        .buttonStyle(PressScale(scale: 0.96))
        .contextMenu { TitleMenu(title: title) }
        #endif
    }

    #if !os(tvOS)
    /// On Watch's own page (iPhone, iPad, the Mac): the page's sizes.
    @Environment(\.watchMetrics) private var metrics
    #endif

    #if os(tvOS)
    @Environment(\.displayScale) private var displayScale

    /// Apple TV: the system's own tile, as the TV app's posters. The poster (250 by 375) lifts, tilts and catches the
    /// light under the remote, and its name sits under it on up to two lines, moving out of its way. (It was a
    /// 160-point poster that grew by a tenth, with a name cut to one line.)
    private var tvLockup: some View {
        Button {
            open()
        } label: {
            Color.clear.frame(width: width, height: width * 1.5)
                .overlay { Artwork(url: tvLarge(poster), maxPixel: Int(width * 1.5 * displayScale)) }
                .overlay(alignment: .topTrailing) {
                    if title.watched == true {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 30)).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .black.opacity(0.5)).padding(10)
                    }
                }
                .clipped()
                // The view the remote lifts (the style rounds its corners itself).
                .hoverEffect(.highlight)
            VStack(alignment: .leading, spacing: 2) {
                // Two lines kept for every name, so a row's tiles are all one height.
                Text(title.title).font(.caption.weight(.medium)).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                if let caption = title.caption {
                    Text(caption).font(.caption2).foregroundStyle(Color.accentColor).lineLimit(1)
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .buttonStyle(.borderless)
        // Play/Pause on the remote plays the title it's on, as the TV app does (one with nothing to play yet, a show
        // not started, opens its page).
        .onPlayPauseCommand {
            #if os(tvOS)
            // A camera alert's card is up: the button opens its camera (the card says so).
            if TVAlerts.shared.takePlayPause() { return }
            #endif
            guard let p = title.play else { open(); return }
            PlayRouter.start(p, fleet: fleet)
        }
        .contextMenu { TitleMenu(title: title) }
    }

    /// Its page, with this tile's picture and name at the top while the rest loads.
    private func open() {
        TitleCache.shared.opening(title)
        openTitle(title.id)
    }
    #endif
}

/// A poster's shadow, cast by a plain card the poster's shape behind it. (A shadow on the clipped picture itself is
/// worked out off screen for every poster on every frame of a scroll; a plain shape's isn't.) The card is covered by
/// the picture once it has loaded.
struct PosterShadow: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Palette.cardFill)
            .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
    }
}

struct ContinueTile: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.openTitle) private var openTitle
    @Environment(\.watchChanged) private var watchChanged
    @Environment(\.posterWidth) private var width
    var item: ContinueItem
    /// Its poster's address, as Watch worked it out.
    var poster: URL?
    /// Its title's wide picture, when it has one (the tile is a wide still, as the TV app's Up Next).
    var still: URL? = nil
    #if os(tvOS)
    @Environment(\.displayScale) private var displayScale
    #else
    /// On Watch's own page (iPhone, iPad, the Mac): the page's sizes.
    @Environment(\.watchMetrics) private var metrics
    #endif

    var body: some View {
        #if os(tvOS)
        tvLockup
        #else
        // iPhone, iPad and the Mac: a wide still, as the Apple TV's. The title's own wide picture with how far it got
        // across its foot, then its name and what's next or what's left under it. A click goes on from where it got
        // to. (It was a poster.)
        let w = metrics?.still ?? 220, h = w * 9 / 16
        Button {
            PlayRouter.start(item.play, fleet: fleet)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear.frame(width: w, height: h)
                    .overlay {
                        if let still {
                            Artwork(url: still, maxPixel: 900)
                        } else {
                            // No wide picture: its poster whole, over a soft copy of itself.
                            BlurredArtwork(url: poster, radius: 30, maxPixel: 256)
                            Artwork(url: poster, contentMode: .fit, maxPixel: 512)
                        }
                    }
                    // How far it got, across the still's foot on a soft shade.
                    .overlay(alignment: .bottom) {
                        if item.progress > 0 {
                            Capsule().fill(.white.opacity(0.3)).frame(height: 4)
                                .overlay(alignment: .leading) { Capsule().fill(.white).frame(width: (w - 24) * item.progress) }
                                .frame(width: w - 24)
                                .padding(.bottom, 10).padding(.top, 28)
                                .frame(maxWidth: .infinity)
                                .background { LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom) }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .background { PosterShadow() }
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name)
                        .font(metrics.map { Font.system(size: $0.tile, weight: .semibold) } ?? Font.footnote.weight(.semibold))
                        .lineLimit(2).multilineTextAlignment(.leading)
                    Text(subtitle).font(metrics.map { Font.system(size: $0.tileLine) } ?? Font.caption)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                // The same room under every still (a name on two lines fits), so the row's tiles are all one height.
                .frame(width: w, height: metrics?.tileWords, alignment: .topLeading)
            }
        }
        .buttonStyle(PressScale(scale: 0.96))
        .contextMenu { menu }
        #endif
    }

    /// The long-press menu.
    @ViewBuilder private var menu: some View {
        Button(item.play.label ?? "Play") { PlayRouter.start(item.play, fleet: fleet) }
        if let r = item.restart { Button(r.label ?? "Start Over") { PlayRouter.start(r, fleet: fleet, fromStart: true) } }
        PlayOnMenu(action: item.play)
        if let id = item.titleId { Button(item.kind == "show" ? "Episodes" : "Details") { openTitle(id) } }
        Button(role: .destructive) {
            act {
                guard let c = WatchSources.current(fleet) else { throw TVError.notPaired }
                try await c.removeContinue(key: item.key, title: item.playTitle)
                watchChanged(removed: item.key)
            }
        } label: { Text("Remove from Continue Watching") }
    }

    #if os(tvOS)
    /// Apple TV: a wide still (400 by 225), as the TV app's Up Next: the title's own wide picture with how far it got
    /// across its foot, then the name and what's next or what's left under it. The system's own tile, which lifts and
    /// catches the light under the remote. A click goes on from where it got to (it used to open the title's page
    /// under a play symbol; the page is still in the long-press menu), and so does Play/Pause on the remote.
    private var tvLockup: some View {
        let w = TVWatch.still, h = TVWatch.still * 9 / 16
        return Button {
            PlayRouter.start(item.play, fleet: fleet)
        } label: {
            Color.clear.frame(width: w, height: h)
                .overlay {
                    if let still {
                        Artwork(url: still, maxPixel: Int(w * displayScale))
                    } else {
                        // No wide picture: its poster whole, over a soft copy of itself.
                        BlurredArtwork(url: tvLarge(poster), radius: 30, maxPixel: 256)
                        Artwork(url: tvLarge(poster), contentMode: .fit, maxPixel: Int(h * displayScale))
                    }
                }
                .overlay(alignment: .bottom) { if item.progress > 0 { TVProgressFoot(progress: item.progress) } }
                .clipped()
                // The view the remote lifts (the style rounds its corners itself).
                .hoverEffect(.highlight)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.caption.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            // The same room under every still (a name on two lines fits), so the row's tiles are all one height.
            .frame(width: w, height: TVWatch.continueWords, alignment: .topLeading)
        }
        .buttonStyle(.borderless)
        .onPlayPauseCommand {
            #if os(tvOS)
            // A camera alert's card is up: the button opens its camera (the card says so).
            if TVAlerts.shared.takePlayPause() { return }
            #endif
            PlayRouter.start(item.play, fleet: fleet)
        }
        .contextMenu { menu }
    }
    #endif

    private var subtitle: String {
        if item.upNext == true { return "Next · " + (item.code ?? "") }
        let left = timeLeft(position: item.position, duration: item.duration) ?? ""
        return [item.code, left].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
    }

    private func act(_ op: @escaping () async throws -> Void) { Task { do { try await op() } catch { fleet.show(error) } } }
}

/// The long-press menu on a poster.
struct TitleMenu: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.watchChanged) private var watchChanged
    var title: Title
    var body: some View {
        if let p = title.play {
            Button(p.label ?? "Play") { PlayRouter.start(p, fleet: fleet) }
            if (p.position ?? 0) > 0 { Button("Start Over") { PlayRouter.start(p, fleet: fleet, fromStart: true) } }
            PlayOnMenu(action: p)
        }
    }
}

/// "Play On…" any TV, or every TV together (Drive videos). [then] runs once a play has gone out (a sheet closes).
struct PlayOnMenu: View {
    @Environment(Fleet.self) private var fleet
    var action: PlayAction
    var fromStart = false
    var then: () -> Void = {}
    var body: some View {
        // Paired and linked TVs only (one heard on the Wi‑Fi but not paired can't be asked to play).
        let tvs = fleet.tvs.filter { !$0.isUnpaired }
        if tvs.count > 1 {
            Menu {
                ForEach(tvs) { tv in
                    Button { if PlayRouter.start(action, fleet: fleet, on: tv, fromStart: fromStart) { then() } } label: {
                        Text(tv.name); Text(statusWord(tv))
                    }
                    .disabled(!tv.online || tv.link == "refused" || (!action.isDrive && fleet.hubClient()?.hub.id != tv.id))
                }
                if action.isDrive {
                    Divider()
                    Button("Watch Together on All TVs") { if PlayRouter.together(action, fleet: fleet) { then() } }
                }
            } label: { Text("Play On…") }
        }
    }
}

/// Where a Play goes: the remote's TV (through the hub that holds the library), as the phone page routes it.
@MainActor
enum PlayRouter {
    /// Starts [a] on [tv] (the remote's TV when nil). False when there's nowhere to play it (and says so).
    @discardableResult
    static func start(_ a: PlayAction, fleet: Fleet, on tv: FleetTV? = nil, fromStart: Bool = false) -> Bool {
        #if os(tvOS)
        // A film Apple's player stutters on plays in the app's own player (`OwnPlayer`, below). Only one that player
        // couldn't open goes to the TV this Apple TV is plugged into (`TVHandOff`), when one has been chosen and is on.
        if tv == nil, a.isDrive, TVHandOff.knows(a.key), OwnPlayer.hasGivenUp(on: a.key), let screen = TVHandOff.screen(fleet) {
            return start(a, fleet: fleet, on: screen, fromStart: fromStart)
        }
        #endif
        // Settings → Watch: Play plays on this device (Play On… still picks a TV).
        if tv == nil, PhonePlayback.playsHere, PhonePlayback.canPlay(a) {
            // The film playing here now keeps its place first: Play pressed again on that same film (its tile, its
            // page's Resume) closes it and opens it again from where it is, not from its last report, up to ten
            // seconds back.
            PhonePlayback.keepPlaces()
            guard let p = PhonePlayback.play(a, fleet: fleet, fromStart: fromStart) else { return false }
            #if os(tvOS)
            // Apple TV: in the app's own player when it's one of its films (the ones Apple's player stutters on, or
            // every film when Settings says so), else in Apple's.
            OwnPlayer.start(p)
            #elseif os(iOS)
            // The film starts loading at once; Apple's player shows over the topmost screen as soon as the title page
            // that asked has closed.
            // (In the app's own player when it's a film Apple's player has been seen reading from two places.)
            PhoneOwnPlayer.start(p)
            #else
            // In a player window of its own, straight away (it opens over the title's page): the app's own player's
            // when it's a film Apple's player has handed over on this Mac.
            MacOwnPlayer.start(p)
            #endif
            // The family's latest place for it, asked for as it starts (this device's can be minutes behind).
            PhonePlayback.catchUp(p, fromStart: fromStart)
            return true
        }
        guard let c = fleet.hubClient(), let target = tv ?? fleet.selected, !target.isUnpaired else {
            fleet.show(TVError.notPaired)
            return false
        }
        let id = target.id == c.hub.id ? "this" : target.id
        let name = target.name
        Task {
            do {
                // The client tells the fleet, which asks the TV again at once and a moment later.
                let r = try await c.start(a, on: id, fromStart: fromStart)
                if r.started?.bool == false { fleet.alert("Ready on \(name)", r.message ?? "Open Woodruff on \(name) to start it.") }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await fleet.refresh()
            } catch { fleet.show(error) }
        }
        return true
    }

    @discardableResult
    static func together(_ a: PlayAction, fleet: Fleet) -> Bool {
        guard let c = fleet.hubClient() else {
            fleet.show(TVError.notPaired)
            return false
        }
        Task {
            do {
                let r = try await c.start(a, on: "all")
                let n = r.started?.int ?? 0
                let of = r.of ?? n
                let missed = r.failed ?? []
                var words = n == of ? "Playing on \(n) TVs." : "Playing on \(n) of \(of) TVs."
                if !missed.isEmpty { words += " Not on " + missed.joined(separator: ", ") + "." }
                fleet.say("Watching Together", words)
            } catch { fleet.show(error) }
        }
        return true
    }
}

/// A film's or show's page, as a sheet: backdrop, Play, the story, seasons and episodes. Opened again, it shows at once
/// what it showed last time (and reads the title again behind it); opened from a tile, the tile's picture and name are
/// at its top while the rest loads. (On Apple TV it's a page over the whole screen: `tvPage`.)
struct TitleSheet: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    @Environment(\.watchChanged) private var watchChanged
    var id: String
    /// The title as the TV answered here (until then, what it said the last time this title was opened shows).
    @State private var d: TitleDetails?
    /// The season picked; nil until the title has been read here (the one the TV suggests: the one in progress).
    @State private var picked: Int?
    @State private var episodes: [Episode] = []
    @State private var loadingEpisodes = false
    /// The season the episodes shown belong to.
    @State private var episodesSeason: String?
    @State private var episodesNote: String?
    /// Why the title couldn't be read (with Try Again, instead of a spinner that never ends).
    @State private var failed: String?
    /// The page's own read is under way (`load`).
    @State private var reading = false
    /// Play pressed while the page's own read was under way, so on what the title said the last time it was read
    /// (opened before, or the banner's look at its story): for a show that can be an episode finished since, which then
    /// played again from where it had been, and Continue Watching went back to it. Played once the read is in, as it
    /// says then.
    @State private var playOnRead: PlayAction?
    #if os(macOS)
    /// How tall the sheet's contents are (its window follows them).
    @State private var macContentHeight: CGFloat = 0
    #endif

    private var client: (any WatchSource)? { WatchSources.current(fleet) }

    /// A play went out: the sheet closes, so what's playing shows. A Play held while the page was read goes with it
    /// (`playOnRead`): left, it went out by itself when a Try Again's read ended, after the page had closed or the film
    /// had been sent to a TV, and the film opened here over Watch.
    private func played() {
        playOnRead = nil
        dismiss()
    }

    /// The page closed by someone: a Play held while it was read goes too (`played`).
    private func close() {
        playOnRead = nil
        dismiss()
    }

    /// The page's Play: at once, or while the page's own read is still coming in, as soon as it's in (`playOnRead`).
    private func play(_ p: PlayAction) {
        if d == nil && reading {
            playOnRead = p
            return
        }
        if PlayRouter.start(p, fleet: fleet) { played() }
    }

    /// Play pressed while the page's own read comes in, and it still hasn't a few seconds on (a slow TV): what was
    /// pressed plays then, as it did before, not nothing for as long as the TV takes. (Not once the page is closed.)
    private func playWhenSlow() async {
        guard playOnRead != nil else { return }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        guard !Task.isCancelled, let p = playOnRead else { return }
        playOnRead = nil
        if PlayRouter.start(p, fleet: fleet) { played() }
    }

    /// What's shown: the answer read here, else the one kept from the last time this title was opened.
    private func details(_ c: (any WatchSource)?) -> TitleDetails? { d ?? TitleCache.shared.details(hub: c?.sourceID, id: id) }

    /// What Play would play, fetched ahead when it plays here (so it starts the moment Play is pressed).
    private var warmPlay: PlayAction? { details(client)?.play ?? TitleCache.shared.tile(id)?.play }

    /// The season shown: the one picked, else the one the TV suggests.
    private func season(of d: TitleDetails?) -> Int { picked ?? d?.season ?? 0 }

    #if os(tvOS)
    @FocusState private var tvFocus: String?
    #endif

    var body: some View {
        #if os(tvOS)
        tvPage
        #else
        sheetBody
        #endif
    }

    #if os(tvOS)
    /// Apple TV: the title's own page, as the TV app's. Its picture fills the screen; over the lower left are its name,
    /// the lines about it and its story; under them Play (where the remote starts) with Start Over and Play On beside
    /// it; and for a show its episodes (for a collection its films) as one shelf of large stills across the foot of
    /// the screen, starting at the one to watch next, with the season above it. Menu closes it. (It was a card the
    /// width of a phone, with an X in its corner and episodes one at a time.)
    private var tvPage: some View {
        let c = client
        let shown = details(c)
        let season = self.season(of: shown)
        let tile = TitleCache.shared.tile(id)
        let t: SheetTop? = shown.map { top($0, c) } ?? tile.map { top($0, c) }
        let films = shown?.films ?? []
        // What's on the shelf: a collection's films, else the episodes of the season shown.
        let shelf = films.isEmpty ? episodes : films
        // A show or a collection has a shelf across the foot of its page (a show's is known from its tile before the
        // title is read, so the page keeps its place when the episodes arrive).
        let hasShelf = !films.isEmpty || !(shown?.seasons ?? []).isEmpty || (shown == nil && tile?.kind == "show")
        // The one to go on with (what Play plays): the shelf starts there.
        let next = Self.nextUp(shelf, playing: t?.play?.key)
        // Where the remote starts: Play, or what stands in its place while the title is read; with no Play to come (a
        // collection), the one to go on with.
        let startOn: String = t?.play != nil || shown == nil ? "play" : (next ?? "play")
        return VStack(alignment: .leading, spacing: 0) {
            tvWords(t, shown, roomy: !hasShelf)
            tvActions(t, read: shown != nil)
                .padding(.top, 26)
            if hasShelf {
                tvShelf(shown, shelf, next: next, season: season, art: t?.art, c)
                    .padding(.top, 30)
            }
        }
        // At the foot of the screen, from its left edge. (No spacer above the words: one would be given half of the
        // room the buttons and the shelf leave, and the story cut short for it.)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background { tvBackdrop(t?.art, shelf: hasShelf) }
        .defaultFocus($tvFocus, startOn)
        // Play/Pause plays the title from anywhere on its page (on an episode, that episode).
        .onPlayPauseCommand {
            #if os(tvOS)
            // A camera alert's card is up: the button opens its camera (the card says so).
            if TVAlerts.shared.takePlayPause() { return }
            #endif
            if let p = t?.play { play(p) }
        }
        // Play wasn't known as the page opened (a show not started yet, or a title opened before it was read) and now
        // is: the remote goes to it, unless it has been moved onto something else meanwhile. (The remote used to be
        // left on the X, and the next click closed the card.)
        .onChange(of: t?.play == nil) { wasMissing, missing in
            guard wasMissing, !missing, tvFocus == nil || tvFocus == "play" else { return }
            Task { @MainActor in tvFocus = "play" }
        }
        // No Play to come (a collection): the same for the one to go on with, as soon as it's there (and as the page
        // opens, when it's known already). Only from Play's place or from nowhere: never off something the remote was
        // moved to.
        .onChange(of: next == nil, initial: true) { _, missing in
            guard !missing, shown != nil, t?.play == nil, tvFocus == nil || tvFocus == "play" else { return }
            Task { @MainActor in tvFocus = next }
        }
        .task { await load() }
        // (And the season's own id: the answer read now can list another season at that place than the one kept from
        // last time, and the kept one's read, no longer shown, left the episodes loading for good.)
        .task(id: "\(shown?.id ?? "")|\(season)|\(shown?.seasons?[safe: season]?.id ?? "")") { await loadEpisodes() }
        .task(id: warmPlay?.key) { if let p = warmPlay { PhonePlayback.warm(p) } }
        .task(id: playOnRead != nil) { await playWhenSlow() }
        // (Closed with Menu: a Play held while it was read goes too, `played`.)
        .onDisappear { playOnRead = nil }
        .sheetBanner()
    }

    /// Apple TV: the one to go on with on a shelf: the one Play plays; else the next one, one part watched, or the
    /// first not watched yet (the first of all when every one has been).
    private static func nextUp(_ shelf: [Episode], playing key: String?) -> String? {
        if let key, shelf.contains(where: { $0.key == key }) { return key }
        if let e = shelf.first(where: { $0.upNext == true }) { return e.id }
        if let e = shelf.first(where: { $0.progress > 0 && $0.watched != true }) { return e.id }
        return (shelf.first(where: { $0.watched != true }) ?? shelf.first)?.id
    }

    /// Apple TV: the title's picture across the whole screen, shaded from the left for the words over it, with the
    /// system's material rising from its foot behind the buttons and the shelf, as the TV app's own pages have it.
    private func tvBackdrop(_ art: URL?, shelf: Bool) -> some View {
        // How far up the screen the material is whole (0 to 1 from the bottom): behind a shelf, or only a film's foot.
        let whole: CGFloat = shelf ? 0.54 : 0.12
        // The material only as tall as it can be seen (and 160 points above that, so its blur's own edge is where it's
        // already gone), its fade the same on screen: a film's page masked away the top 60% of a material the whole
        // screen tall, all of which was blurred again whenever what's under it changed.
        let tall = min(1, whole + 0.43)
        return Color.black
            .overlay { Artwork(url: art, maxPixel: 2400) }
            .overlay {
                GeometryReader { g in
                    Rectangle().fill(.regularMaterial)
                        .mask {
                            LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: whole / tall),
                                                   .init(color: .black.opacity(0.35), location: (whole + 0.12) / tall),
                                                   .init(color: .clear, location: (whole + 0.28) / tall)],
                                           startPoint: .bottom, endPoint: .top)
                        }
                        .frame(height: g.size.height * tall)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
            .overlay {
                LinearGradient(stops: [.init(color: .black.opacity(0.75), location: 0), .init(color: .black.opacity(0.3), location: 0.5),
                                       .init(color: .clear, location: 0.85)], startPoint: .leading, endPoint: .trailing)
            }
            .clipped()
            .ignoresSafeArea()
    }

    /// Apple TV: the name, the lines about it and the story. [roomy]: a film's page, with no shelf under them.
    private func tvWords(_ t: SheetTop?, _ d: TitleDetails?, roomy: Bool) -> some View {
        let about = d.map { tvAbout($0) } ?? ""
        return VStack(alignment: .leading, spacing: 12) {
            Text(t?.title ?? "")
                .font(.system(size: roomy ? 76 : 60, weight: .heavy))
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .shadow(color: .black.opacity(0.5), radius: 12)
            if !about.isEmpty {
                Text(about).font(.system(size: 26, weight: .semibold)).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
            }
            if let f = t?.facts, !f.isEmpty {
                Text(f).font(.system(size: 26, weight: .semibold)).foregroundStyle(.white.opacity(0.75)).lineLimit(2)
            }
            // The story gives way first when the page is full (the lines above it keep their room).
            if let o = d?.overview, !o.isEmpty {
                Text(o).font(.body).foregroundStyle(.white.opacity(0.9)).lineLimit(roomy ? 6 : 3).layoutPriority(-1)
            }
            if roomy, let cast = d?.cast, !cast.isEmpty {
                Text("Starring " + cast.joined(separator: ", ")).font(.caption).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
            }
            if let failed, d == nil {
                Text(failed).font(.body).foregroundStyle(.white.opacity(0.9)).lineLimit(3)
            }
        }
        .frame(maxWidth: 1000, alignment: .leading)
    }

    /// Apple TV: the year, what kind of film or show it is and how well it's rated, on a line of their own.
    private func tvAbout(_ d: TitleDetails) -> String {
        var about: [String] = []
        if let year = d.year { about.append(String(year)) }
        if let genres = d.genres, !genres.isEmpty { about.append(genres.prefix(3).joined(separator: ", ")) }
        if let rating = d.rating { about.append(String(format: "★ %.1f", rating)) }
        return about.joined(separator: " · ")
    }

    /// Apple TV: Play (or Resume), with Start Over and Play On beside it. Play is one button from the moment the page
    /// opens, never rebuilt, so the remote stays on it: it turns while the title is read (a click then does nothing),
    /// and offers Try Again if it can't be. [read]: the title has been read (now or before).
    private func tvActions(_ t: SheetTop?, read: Bool) -> some View {
        HStack(spacing: 24) {
            if t?.play != nil || !read {
                Button {
                    if let p = t?.play {
                        // Closes once the play has gone out; if there's nowhere to play it, stays open and says why.
                        play(p)
                    } else if failed != nil {
                        failed = nil
                        Task { await load() }
                    }
                } label: {
                    Group {
                        if playOnRead != nil {
                            // Pressed while the title is read: it plays as soon as it's in.
                            ProgressView()
                        } else if let p = t?.play {
                            Label((p.position ?? 0) > 0 ? "Resume" : (p.label ?? "Play"), systemImage: "play.fill")
                        } else if failed != nil {
                            Text("Try Again")
                        } else {
                            ProgressView()
                        }
                    }
                    // The widest of the row, and the same width whatever it says.
                    .frame(minWidth: 240)
                }
                .buttonStyle(.glassProminent)
                .focused($tvFocus, equals: "play")
            }
            if let p = t?.play {
                // Part watched: Start Over beside Resume.
                if (p.position ?? 0) > 0 || t?.restart != nil {
                    Button("Start Over") { if PlayRouter.start(t?.restart ?? p, fleet: fleet, fromStart: true) { played() } }
                }
                PlayOnMenu(action: p, then: { played() }).menuStyle(.button)
            }
        }
        .buttonStyle(.glass)
        // A section across the screen: Up from anywhere on the shelf lands here, on Play.
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
    }

    /// Apple TV: the season (a picker when there's more than one), then its episodes as a shelf across the screen. A
    /// collection's films the same way.
    private func tvShelf(_ d: TitleDetails?, _ shelf: [Episode], next: String?, season: Int, art: URL?, _ c: (any WatchSource)?) -> some View {
        let films = d?.films ?? []
        let seasons = d?.seasons ?? []
        // A film has only its name under its still; an episode its number, name and story.
        let words = films.isEmpty ? TVWatch.episodeWords : TVWatch.filmWords
        return VStack(alignment: .leading, spacing: 6) {
            if !films.isEmpty {
                Text("In This Collection").font(TVWatch.heading)
            } else if seasons.count > 1 {
                Picker("Season", selection: Binding(get: { season }, set: { picked = $0 })) {
                    ForEach(Array(seasons.enumerated()), id: \.offset) { i, s in Text(s.name).tag(i) }
                }
                .pickerStyle(.menu)
                .focused($tvFocus, equals: "season")
                // A section across the screen: Up from anywhere on the shelf lands here, not past it.
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()
            } else {
                Text(seasons.first?.name ?? "Episodes").font(TVWatch.heading)
            }
            if !shelf.isEmpty {
                TVEpisodeShelf(items: shelf, next: next, words: words, client: c, fallback: art, focus: $tvFocus,
                               changed: {
                                   watchChanged()
                                   Task { if films.isEmpty { await loadEpisodes() } else { await load() } }
                               },
                               played: { played() })
            } else if let episodesNote, !loadingEpisodes {
                // Why there are none, with a way to ask again.
                VStack(alignment: .leading, spacing: 20) {
                    Text(episodesNote).font(.body).foregroundStyle(.secondary)
                    Button("Try Again") { Task { await loadEpisodes() } }
                        .buttonStyle(.glass)
                        .focused($tvFocus, equals: "again")
                }
                .frame(maxWidth: .infinity, minHeight: TVWatch.shelfHeight(words: words), alignment: .topLeading)
                .focusSection()
            } else {
                // Still being read: the shelf's own shapes, so the page keeps its place when they arrive.
                HStack(alignment: .top, spacing: TVWatch.gap) {
                    ForEach(0..<4, id: \.self) { _ in
                        Placeholder().frame(width: TVWatch.still, height: TVWatch.still * 9 / 16)
                    }
                }
                .padding(.top, TVWatch.shelfLift)
                .frame(height: TVWatch.shelfHeight(words: words), alignment: .top)
                .shimmer()
            }
        }
    }
    #endif

    /// The story and the episodes. On iPhone and iPad each row is built as it scrolls into view (a season is dozens of
    /// rows, each with a picture and a menu, all built as the page opened); elsewhere all at once: the Mac sizes the
    /// page from them, and the Apple TV's focus needs them there.
    @ViewBuilder private func detailStack<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        #if os(iOS)
        LazyVStack(alignment: .leading, spacing: 14) { content() }
        #else
        VStack(alignment: .leading, spacing: 14) { content() }
        #endif
    }

    @ViewBuilder private var sheetBody: some View {
        // Worked out once for the sheet (the episodes' pictures are handed their addresses).
        let c = client
        let shown = details(c)
        let season = self.season(of: shown)
        // The top: the title's own once it's read, else the tile's it was opened from (its picture and name at once).
        // One view either way, so it stays as the rest arrives: as two, the whole top faded out and in again as the
        // title came in, its picture dimming for a moment.
        let head: SheetTop? = shown.map { top($0, c) } ?? TitleCache.shared.tile(id).map { top($0, c) }
        sheetStack {
            ScrollView {
                VStack(spacing: 0) {
                    if let head {
                        VStack(alignment: .leading, spacing: 0) {
                            header(head)
                            if let d = shown {
                                detailStack {
                                    if let o = d.overview { Text(o).font(.body).foregroundStyle(.primary.opacity(0.9)) }
                                    if let cast = d.cast, !cast.isEmpty { Text("Starring " + cast.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary) }
                                    if let seasons = d.seasons, !seasons.isEmpty {
                                        Menu {
                                            Picker("Season", selection: Binding(get: { season }, set: { picked = $0 })) {
                                                ForEach(Array(seasons.enumerated()), id: \.offset) { i, s in Text(s.name).tag(i) }
                                            }
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(seasons[safe: season]?.name ?? "Season").font(.title3.bold())
                                                Image(systemName: "chevron.down").font(.subheadline.weight(.bold)).foregroundStyle(.secondary)
                                            }
                                            .foregroundStyle(.primary)
                                        }
                                        #if os(macOS)
                                        // Just its name and the arrow, lined up with the text above (no pop-up button around it).
                                        .menuStyle(.button)
                                        .buttonStyle(.plain)
                                        .menuIndicator(.hidden)
                                        .fixedSize()
                                        #endif
                                        .padding(.top, 8)
                                        if loadingEpisodes && episodes.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                                        if let episodesNote, episodes.isEmpty && !loadingEpisodes {
                                            Text(episodesNote).font(.subheadline).foregroundStyle(.secondary)
                                            ActionButton(action: { await loadEpisodes() }) { Text("Try Again") }
                                                .buttonStyle(.glass)
                                        }
                                        ForEach(episodes) { e in
                                            EpisodeRow(episode: e, still: c?.artURL(e.still, small: true), show: d.title, poster: d.poster,
                                                       changed: { watchChanged(); Task { await loadEpisodes() } }, played: { played() })
                                        }
                                    }
                                    if let films = d.films, !films.isEmpty {
                                        Text("In This Collection").font(.title3.bold()).padding(.top, 8)
                                        ForEach(films) { e in
                                            EpisodeRow(episode: e, still: c?.artURL(e.still, small: true), changed: { watchChanged(); Task { await load() } }, played: { played() })
                                        }
                                    }
                                }
                                .modifier(SheetSectionPadding())
                            } else {
                                // Opened from a tile: the rest as it arrives.
                                Group {
                                    if let failed {
                                        VStack(alignment: .leading, spacing: 10) {
                                            Text("Can’t Load This Title").font(.headline)
                                            Text(failed).font(.subheadline).foregroundStyle(.secondary)
                                            ActionButton(action: { await load() }) { Text("Try Again") }
                                                .buttonStyle(.glass)
                                        }
                                    } else {
                                        ProgressView().frame(maxWidth: .infinity).padding(.top, 20)
                                    }
                                }
                                .modifier(SheetSectionPadding())
                            }
                        }
                    } else if let failed {
                        VStack(spacing: 14) {
                            EmptyState(symbol: "wifi.exclamationmark", title: "Can’t Load This Title", message: failed)
                            ActionButton(action: { await load() }) { Text("Try Again") }
                                .buttonStyle(.glass)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 120)
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 160)
                    }
                }
                #if os(macOS)
                // How tall it all is, so the window is as tall as what it shows (up to a point, then it scrolls).
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height.rounded() }) { h in
                    if abs(h - macContentHeight) > 1 { macContentHeight = h }
                }
                #endif
            }
            #if os(macOS)
            // One deep blue behind it all: the picture's foot fades into it.
            .background { Self.macSheetColor }
            // Close is a round button over the picture's corner (Esc closes it too). No toolbar: on the Mac a sheet's
            // toolbar is a grey strip across its foot, with Close alone in it.
            .overlay(alignment: .topTrailing) {
                Button { close() } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 30, height: 30).glass(Circle()).environment(\.colorScheme, .dark)
                        .contentShape(Circle())
                }
                .buttonStyle(PressScale())
                .keyboardShortcut(.cancelAction)
                .help("Close (Esc)")
                .accessibilityLabel("Close")
                .padding(14)
            }
            #else
            .ignoresSafeArea(edges: .top)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { close() } } }
            #endif
            .task { await load() }
            // The episodes of the season picked (and of the first one shown, as soon as the title shows). By the
            // season's own id too: the answer read now can list another season at that place than the one kept from
            // last time, and the kept one's read, no longer shown, left the episodes loading for good.
            .task(id: "\(shown?.id ?? "")|\(season)|\(shown?.seasons?[safe: season]?.id ?? "")") { await loadEpisodes() }
            // Its Play made ready to start at once.
            .task(id: warmPlay?.key) { if let p = warmPlay { PhonePlayback.warm(p) } }
            .task(id: playOnRead != nil) { await playWhenSlow() }
            // (Swiped down: a Play held while it was read goes too, `played`.)
            .onDisappear { playOnRead = nil }
        }
        // Errors from here (a play that failed, Mark as Watched) show over the sheet, not hidden behind it.
        .sheetBanner()
        #if os(macOS)
        // Light text on the blues, as everywhere else in the app.
        .environment(\.colorScheme, .dark)
        .frame(width: Self.macWidth, height: macHeight)
        #endif
    }

    /// The sheet's own stack, for its close button in the bar at its top (iPhone and iPad). The Mac's sheet has its
    /// close button over the picture and needs none.
    @ViewBuilder private func sheetStack<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        #if os(macOS)
        content()
        #else
        NavigationStack { content() }
        #endif
    }

    #if os(macOS)
    /// The Mac's sheet: as wide as the picture across its top reads well, and exactly as tall as what it shows (the
    /// picture, the words, a show's episodes), up to most of the screen; then it scrolls. Never shorter than the
    /// picture and a few lines, so a title still loading opens at about the size it will be.
    static let macWidth: CGFloat = 820
    /// The sheet's colour: the app's deep blue.
    static let macSheetColor = Color(red: 0.055, green: 0.098, blue: 0.165)
    private var macHeight: CGFloat {
        let least = (Self.macWidth * 9 / 16 + 96).rounded()
        let screen = (NSScreen.main?.visibleFrame.height ?? 900) - 120
        let tallest = max(least, min(900, screen))
        return min(tallest, max(least, macContentHeight))
    }
    #endif

    private func top(_ d: TitleDetails, _ c: (any WatchSource)?) -> SheetTop {
        SheetTop(title: d.title, art: c?.artURL(d.backdrop ?? d.poster), facts: facts(d), play: d.play, restart: d.restart,
                 isFilm: d.kind == "movie", poster: d.poster)
    }

    /// The top as the tile it was opened from knew it (its year: the rest of the line comes with the details).
    private func top(_ t: Title, _ c: (any WatchSource)?) -> SheetTop {
        SheetTop(title: t.title, art: c?.artURL(t.backdrop ?? t.poster), facts: "", play: t.play, restart: nil,
                 isFilm: t.kind == "movie", poster: t.poster)
    }

    @ViewBuilder private func header(_ top: SheetTop) -> some View {
        #if os(macOS)
        // The Mac: the picture across the top of the sheet, edge to edge, its foot fading into the sheet's own colour,
        // with the name, the line about it and Play over that foot: the picture and what's under it are one piece.
        // (The name and the buttons were in a block of their own under a hard-edged picture.)
        Color.clear.aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay { Artwork(url: top.art, maxPixel: 1800) }
            .overlay {
                LinearGradient(stops: [.init(color: .clear, location: 0.34),
                                       .init(color: Self.macSheetColor.opacity(0.62), location: 0.7),
                                       .init(color: Self.macSheetColor.opacity(0.94), location: 0.9),
                                       .init(color: Self.macSheetColor, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(top.title)
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .shadow(color: .black.opacity(0.45), radius: 10, y: 2)
                    if !top.facts.isEmpty {
                        Text(top.facts).font(.subheadline.weight(.medium)).foregroundStyle(.white.opacity(0.8))
                    }
                    playButtons(top).padding(.top, 6)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.bottom, 2)
            }
        #else
        ZStack(alignment: .bottomLeading) {
            Color.clear.aspectRatio(0.95, contentMode: .fit)
                .overlay { Artwork(url: top.art, maxPixel: 1800) }
                .clipped()
            LinearGradient(stops: [.init(color: .clear, location: 0.3), .init(color: .black.opacity(0.9), location: 1)], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 8) {
                Text(top.title).font(.largeTitle.bold()).foregroundStyle(.white)
                Text(top.facts).font(.footnote.weight(.medium)).foregroundStyle(.white.opacity(0.75))
                playButtons(top).padding(.top, 4)
            }
            .padding(20)
        }
        #endif
    }

    /// Play, Start Over and Play On.
    private func playButtons(_ top: SheetTop) -> some View {
        HStack(spacing: 10) {
            // Closes once the play has gone out; if there's nowhere to play it, stays open and says why.
            if let p = top.play {
                // Pressed while the page is read: it plays as soon as that's in (`playOnRead`), and says so meanwhile, as
                // on Apple TV (it looked as if nothing had happened, for up to three seconds).
                CapsuleButton(title: p.label ?? "Play", symbol: "play.fill") { play(p) }
                    .opacity(playOnRead != nil ? 0.35 : 1)
                    .overlay { if playOnRead != nil { ProgressView().controlSize(.small) } }
                    .disabled(playOnRead != nil)
            }
            if let r = top.restart {
                Button { if PlayRouter.start(r, fleet: fleet, fromStart: true) { played() } } label: {
                    Image(systemName: "arrow.counterclockwise").font(.headline).foregroundStyle(.white)
                        .frame(width: 40, height: 40).glass(Circle()).environment(\.colorScheme, .dark)
                }
                .buttonStyle(PressScale())
                .accessibilityLabel(r.label ?? "Start Over")
                #if os(macOS)
                .help(r.label ?? "Start Over")
                #endif
            }
            if let p = top.play { PlayOnButton(action: p, film: top.isFilm ? top.title : nil, poster: top.poster, then: { played() }) }
        }
    }

    private func facts(_ d: TitleDetails) -> String {
        var f: [String] = []
        // The episode Play plays, as the TVs and the Drive library both name it: "S2 E4 · The Volcano". (It came after
        // Play's own title, which is the player's, "Backyard Science S02E04 The Volcano", or a file's name: only the
        // sample library's was "S2 E4".)
        let episode = d.playName.flatMap { $0.isEmpty ? nil : $0 }
        if let episode { f.append(episode) }
        if let m = d.playMinutes ?? d.runtime {
            if episode == nil { f.append("\(Int(m)) min") }
            f.append("Ends at " + Date().addingTimeInterval(m * 60 - (d.play?.position ?? 0) / 1000).formatted(date: .omitted, time: .shortened))
        }
        if let a = d.ageRating { f.append(a) }
        return f.joined(separator: " · ")
    }

    private func load() async {
        guard let c = client else { failed = TVError.notPaired.localizedDescription; return }
        reading = true
        defer { reading = false }
        do {
            let t = try await c.title(id)
            TitleCache.shared.keep(t, hub: c.sourceID, id: id)
            withAnimation(.smooth) { d = t }
            failed = nil
            // The season the TV suggests (the one in progress), the first time only: a reload keeps the one picked.
            if picked == nil { picked = t.season ?? 0 }
            // Play pressed while it was read: what it says to play now (unless the page was closed meanwhile).
            if playOnRead != nil {
                playOnRead = nil
                if !Task.isCancelled, let p = t.play, PlayRouter.start(p, fleet: fleet) { played() }
            }
        } catch {
            if Task.isCancelled { return }
            if details(c) == nil { failed = error.localizedDescription } else { fleet.show(error) }
            // Play pressed while it was read: what was pressed, as before.
            if let p = playOnRead {
                playOnRead = nil
                if PlayRouter.start(p, fleet: fleet) { played() }
            }
        }
    }

    private func loadEpisodes() async {
        // (No season at the place shown, in an answer that lists fewer than the one kept: nothing is being read.)
        guard let c = client, let d = details(c), let s = d.seasons?[safe: season(of: d)] else { loadingEpisodes = false; return }
        // Another season: its episodes as they were last time (or none, never the last season's) while they're read.
        if episodesSeason != s.id {
            let kept = TitleCache.shared.episodes(hub: c.sourceID, show: d.id, season: s.id)
            episodes = kept ?? []
            episodesSeason = kept == nil ? nil : s.id
        }
        episodesNote = nil
        loadingEpisodes = true
        // Whether [season] is still the one shown. A read started by Try Again, or after Mark as Watched, isn't
        // stopped when another season is picked: one that ended after the new season's put its episodes under the new
        // season's name, and Episode 3 played the old season's.
        func stillShown(_ season: String) -> Bool {
            let now = details(client)
            return now?.seasons?[safe: self.season(of: now)]?.id == season
        }
        // Not when another season was picked meanwhile: its own read is still going.
        defer { if !Task.isCancelled && stillShown(s.id) { loadingEpisodes = false } }
        do {
            let list = try await c.episodes(show: d.id, season: s.id)
            // (The season's own episodes, whichever is shown now.)
            if !Task.isCancelled, !list.episodes.isEmpty { TitleCache.shared.keep(list.episodes, hub: c.sourceID, show: d.id, season: s.id) }
            guard !Task.isCancelled, stillShown(s.id) else { return }
            withAnimation(.smooth) { episodes = list.episodes }
            episodesSeason = s.id
            if list.episodes.isEmpty {
                episodesNote = list.state == "loading" ? "The library is still getting these episodes ready." : "No episodes in \(s.name)."
            }
        } catch {
            if Task.isCancelled || !stillShown(s.id) { return }
            episodesNote = error.localizedDescription
        }
    }
}

/// The padding around a title sheet's details: on the Mac, the same edge as its name and buttons above.
private struct SheetSectionPadding: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content.padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 24)
        #else
        content.padding(20)
        #endif
    }
}

/// The top of a title's sheet: its picture, its name, a line about it, and Play.
private struct SheetTop {
    var title: String
    var art: URL?
    var facts: String
    var play: PlayAction?
    var restart: PlayAction?
    /// A film (not a show or a collection), and its poster: for Download in its menu on iPhone and iPad.
    var isFilm = false
    var poster: String? = nil
}

/// "…" beside Play, with Play On, when there's more than one TV; on iPhone and iPad also with Download, for a film that
/// can be kept on the device. A view of its own: it follows the TVs (they report every couple of seconds) without the
/// whole sheet redrawing with them.
private struct PlayOnButton: View {
    @Environment(Fleet.self) private var fleet
    var action: PlayAction
    /// The film's name (nil for a show: its episodes each have Download in their own menus) and its poster.
    var film: String? = nil
    var poster: String? = nil
    var then: () -> Void

    var body: some View {
        if fleet.tvs.filter({ !$0.isUnpaired }).count > 1 || downloadable {
            Menu {
                PlayOnMenu(action: action, then: then)
                #if os(iOS)
                if let film { DownloadMenuItem(play: action, name: film, poster: poster) }
                #endif
            } label: {
                Image(systemName: "ellipsis").font(.headline).foregroundStyle(.white).frame(width: 40, height: 40).glass(Circle()).environment(\.colorScheme, .dark)
            }
            .menuStyle(.button).buttonStyle(.plain)
            #if os(iOS)
            .accessibilityLabel("More")
            #else
            .accessibilityLabel("Play On…")
            #endif
        }
    }

    /// A film that can be kept on this device (iPhone and iPad): the menu is there for its Download even with one TV.
    private var downloadable: Bool {
        #if os(iOS)
        return film != nil && DownloadMenuItem.offered(action)
        #else
        return false
        #endif
    }
}

/// Titles as their sheets last showed them, so one opened again shows at once (and is read again behind it), and the
/// tiles sheets are opened from, for a sheet's top while the rest loads. The last 50 of each.
@MainActor
final class TitleCache {
    static let shared = TitleCache()
    private var kept = Recent<TitleDetails>(limit: 50)
    private var keptEpisodes = Recent<[Episode]>(limit: 50)
    private var tiles = Recent<Title>(limit: 50)

    func details(hub: String?, id: String) -> TitleDetails? { kept["\(hub ?? "")|\(id)"] }
    func keep(_ d: TitleDetails, hub: String, id: String) { kept.put("\(hub)|\(id)", d) }

    func episodes(hub: String, show: String, season: String) -> [Episode]? { keptEpisodes["\(hub)|\(show)|\(season)"] }
    func keep(_ e: [Episode], hub: String, show: String, season: String) { keptEpisodes.put("\(hub)|\(show)|\(season)", e) }

    /// A tile is opening its title's sheet.
    func opening(_ t: Title) { tiles.put(t.id, t) }
    func tile(_ id: String) -> Title? { tiles[id] }
}

/// The last [limit] things kept, by key (the oldest goes first).
private struct Recent<Value> {
    private var values: [String: Value] = [:]
    private var order: [String] = []
    let limit: Int

    init(limit: Int) { self.limit = limit }

    subscript(key: String) -> Value? { values[key] }

    mutating func put(_ key: String, _ value: Value) {
        if values.updateValue(value, forKey: key) != nil { order.removeAll { $0 == key } }
        order.append(key)
        if order.count > limit { values[order.removeFirst()] = nil }
    }
}

#if os(tvOS)
/// Apple TV: a title's episodes (or a collection's films) as one shelf of large stills across the screen. It starts at
/// the one to watch next: that one is at the shelf's left edge, under Play, so the remote lands on it coming down.
private struct TVEpisodeShelf: View {
    var items: [Episode]
    /// The one to start at.
    var next: String?
    /// How tall the words under each still are (every tile the same).
    var words: CGFloat
    var client: (any WatchSource)?
    /// The picture for one with no still of its own: the title's.
    var fallback: URL?
    /// The page's focus: each tile is known to it by its episode.
    var focus: FocusState<String?>.Binding
    var changed: () -> Void
    var played: () -> Void
    /// The one at the shelf's left edge.
    @State private var atEdge: String?

    init(items: [Episode], next: String?, words: CGFloat, client: (any WatchSource)?, fallback: URL?,
         focus: FocusState<String?>.Binding, changed: @escaping () -> Void, played: @escaping () -> Void) {
        self.items = items
        self.next = next
        self.words = words
        self.client = client
        self.fallback = fallback
        self.focus = focus
        self.changed = changed
        self.played = played
        // At the one to watch next from its first frame (not drawn at the first one and then moved).
        _atEdge = State(initialValue: next)
    }

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: TVWatch.gap) {
                ForEach(items) { e in
                    EpisodeRow(episode: e, still: tvLarge(client?.artURL(e.still)) ?? fallback, changed: changed, played: played, wordsHeight: words)
                        .focused(focus, equals: e.id)
                }
            }
            .scrollTargetLayout()
            // Room over the stills for the one under the remote to lift into.
            .padding(.top, TVWatch.shelfLift)
        }
        .scrollPosition(id: $atEdge, anchor: .leading)
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        // As tall as its tiles, said outright (a lazy row otherwise takes all the height the page has left), and the
        // same as its stand-ins while it's read, so the page keeps its place.
        .frame(height: TVWatch.shelfHeight(words: words))
        // The whole width is the shelf's, so Down reaches it from any button above it.
        .focusSection()
        // Another list (another season picked): from the one to watch next again.
        .onChange(of: items.map(\.id)) { _, _ in atEdge = next }
    }
}
#endif

struct EpisodeRow: View {
    @Environment(Fleet.self) private var fleet
    var episode: Episode
    /// Its picture's address, as the sheet worked it out.
    var still: URL? = nil
    /// The show it's an episode of and that show's poster, for Download in its menu (iPhone and iPad). Without them
    /// (a film in a collection) there's no Download.
    var show: String? = nil
    var poster: String? = nil
    var changed: () -> Void
    /// A play went out (the title's sheet closes, so what's playing shows).
    var played: () -> Void = {}
    #if os(tvOS)
    /// Apple TV: how tall the words under its still are.
    var wordsHeight: CGFloat = TVWatch.episodeWords
    @Environment(\.displayScale) private var displayScale
    #endif

    private var action: PlayAction {
        PlayAction(key: episode.key, title: episode.playTitle, position: episode.position, label: nil, duration: episode.duration, resume: true, latest: nil)
    }

    #if os(tvOS)
    /// Apple TV: a large still (400 by 225) with the episode's number, its name and its story under it: the system's
    /// own tile, which lifts and catches the light under the remote. A click plays it. (It was a row the width of a
    /// phone, with a 132-point still and a play symbol.)
    var body: some View {
        let w = TVWatch.still, h = TVWatch.still * 9 / 16
        Button { if PlayRouter.start(action, fleet: fleet) { played() } } label: {
            Color.clear.frame(width: w, height: h)
                .overlay { Artwork(url: still, maxPixel: Int(w * displayScale)) }
                .overlay(alignment: .topTrailing) {
                    if episode.watched == true {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 30)).symbolRenderingMode(.palette)
                            .foregroundStyle(.black, .white).padding(10)
                    }
                }
                .overlay(alignment: .bottom) {
                    if episode.progress > 0 && episode.watched != true { TVProgressFoot(progress: episode.progress) }
                }
                .clipped()
                // The view the remote lifts (the style rounds its corners itself).
                .hoverEffect(.highlight)
            // The same height under every still, so the shelf's tiles line up: the story takes what the name leaves.
            VStack(alignment: .leading, spacing: 4) {
                if !caption.isEmpty {
                    Text(caption).font(.caption2.weight(.semibold)).foregroundStyle(episode.new == true ? Color.accentColor : .secondary)
                        .textCase(.uppercase).lineLimit(1)
                }
                Text(episode.name).font(.caption.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
                if let o = episode.overview {
                    Text(o).font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.leading).layoutPriority(-1)
                }
            }
            .frame(width: w, height: wordsHeight, alignment: .topLeading)
        }
        .buttonStyle(.borderless)
        // Play/Pause plays this episode, as a click does (not the show's own Play, which the page's Play/Pause plays).
        .onPlayPauseCommand {
            #if os(tvOS)
            // A camera alert's card is up: the button opens its camera (the card says so).
            if TVAlerts.shared.takePlayPause() { return }
            #endif
            if PlayRouter.start(action, fleet: fleet) { played() }
        }
        .contextMenu {
            Button("Play from the Start") { if PlayRouter.start(action, fleet: fleet, fromStart: true) { played() } }
            PlayOnMenu(action: action, then: played)
        }
    }
    #else
    var body: some View {
        Button { if PlayRouter.start(action, fleet: fleet) { played() } } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 14) {
                    Color.clear.frame(width: 132, height: 74)
                        .overlay { Artwork(url: still, maxPixel: 512) }
                        .overlay {
                            Image(systemName: "play.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                                .frame(width: 28, height: 28).glass(Circle(), interactive: false).environment(\.colorScheme, .dark)
                        }
                        .overlay(alignment: .topTrailing) {
                            if episode.watched == true {
                                Image(systemName: "checkmark.circle.fill").font(.callout).symbolRenderingMode(.palette).foregroundStyle(.black, .white).padding(5)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            if episode.progress > 0 && episode.watched != true {
                                Capsule().fill(.white.opacity(0.3)).frame(height: 3)
                                    .overlay(alignment: .leading) { GeometryReader { g in Capsule().fill(.white).frame(width: g.size.width * episode.progress) } }
                                    .padding(.horizontal, 8).padding(.bottom, 6)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(caption).font(.caption2.weight(.semibold)).foregroundStyle(episode.new == true ? Color.accentColor : .secondary).textCase(.uppercase)
                        Text(episode.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                if let o = episode.overview { Text(o).font(.footnote).foregroundStyle(.secondary).lineLimit(3) }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Play from the Start") { if PlayRouter.start(action, fleet: fleet, fromStart: true) { played() } }
            PlayOnMenu(action: action, then: played)
            #if os(iOS)
            if let show {
                DownloadMenuItem(play: action, name: show, detail: [episode.code, episode.name].compactMap { $0 }.joined(separator: " · "), poster: poster)
            }
            #endif
        }
    }
    #endif

    private var caption: String {
        var c: [String] = []
        if episode.new == true { c.append("New") }
        if let n = episode.number { c.append(episode.special == true ? "Special" : "Episode \(n)") }
        if let r = episode.runtime { c.append("\(Int(r)) min") }
        return c.joined(separator: " · ")
    }
}

/// All Movies or TV Shows, sorted and filtered, loading more as you scroll.
struct LibraryGrid: View {
    #if os(tvOS)
    /// Apple TV: where the title page open on [place]'s See All is kept between launches, as Watch's own is (and the
    /// See All itself, in `TVMacRoot`): after an update it opens on that page again, not the top of the library.
    static func keptTitleKey(_ place: String) -> String { "tv.gridTitle.\(place)" }
    #endif
    @Environment(Fleet.self) private var fleet
    @Environment(\.watchChanged) private var watchChanged
    @State private var openTitle: String?
    var place: String

    init(place: String, genre: String? = nil, sort: String = "az") {
        self.place = place
        _genre = State(initialValue: genre)
        _sort = State(initialValue: sort)
    }
    @State private var items: [Title] = []
    @State private var count = 0
    @State private var genres: [String] = []
    @State private var rated = false
    @State private var sort = "az"
    @State private var unwatched = false
    @State private var genre: String?
    @State private var query = ""
    @State private var loading = false
    /// Each new sort, filter or search gets a number: an answer for an older one is dropped, never shown.
    @State private var generation = 0
    @State private var loaded = false
    /// The sorting and filters of what's shown now (the same again when the page comes back: nothing is started over).
    @State private var shownKey: String?
    @State private var failed: String?
    /// The posters of the page just read, being fetched before they're scrolled to.
    @State private var warming: Task<Void, Never>?

    private var heading: String { place == "shows" ? "TV Shows" : "Movies" }
    private var filtered: Bool { unwatched || genre != nil || !query.isEmpty }

    var body: some View {
        // Worked out once for the page: the tiles are handed their posters' addresses.
        let client = WatchSources.current(fleet)
        ScrollView {
            if items.isEmpty, let failed {
                VStack(spacing: 14) {
                    EmptyState(symbol: "wifi.exclamationmark", title: "Can’t Load \(heading)", message: failed)
                    ActionButton(action: { await load(more: false) }) { Text("Try Again") }
                        .buttonStyle(.glass)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 80)
            } else if items.isEmpty && loaded && !loading {
                EmptyState(symbol: "film.stack", title: "Nothing Here", message: filtered ? "Nothing in \(heading) matches these choices." : "Nothing in \(heading) yet.")
                    .padding(.top, 80)
            }
            #if os(tvOS)
            // Apple TV: the same posters as Watch's rows (250 by 375), six across, with room around each for it to lift
            // under the remote. (They were 104 points across, under a search keyboard.)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: TVWatch.poster, maximum: TVWatch.poster), spacing: TVWatch.gap, alignment: .top)], spacing: 50) {
                ForEach(items) { t in
                    PosterTile(title: t, width: TVWatch.poster, poster: client?.artURL(t.poster))
                        .onAppear { nearEnd(t) }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 30)
            #else
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 150), spacing: 12, alignment: .top)], spacing: 18) {
                ForEach(items) { t in
                    PosterTile(title: t, width: 104, poster: client?.artURL(t.poster))
                        .onAppear { nearEnd(t) }
                }
            }
            .padding(16)
            #endif
            if loading { ProgressView().padding() }
        }
        .navigationTitle(heading)
        #if os(macOS)
        .pageSearch(text: $query, prompt: heading) { filterMenu }
        #elseif !os(tvOS)
        // (Not on Apple TV: no keyboard over the posters there. Search is its own tab in the sidebar.)
        .pageSearch(text: $query, prompt: heading)
        #endif
        .environment(\.openTitle, OpenTitleAction(page: "all") { openTitle = $0 })
        // Marked watched here: the checkmarks (and an Unwatched list) follow at once, and so does Watch.
        .environment(\.watchChanged, WatchChanged(page: "all") { key in
            watchChanged(removed: key)
            Task { await reloadShown() }
        })
        // A film played from here stopped (in its own window on the Mac, with this list still on screen), or the
        // family's other devices' places came in: the same, as Watch's rows follow. The list kept what it read before
        // the film: no checkmark, and still under Unwatched, until the page was left and opened again.
        .background {
            StoppedWatcher(stopped: { Task { await reloadShown() } }, synced: {
                // (The TV's library keeps its own.)
                guard client?.sourceID == "drive" else { return }
                Task { await reloadShown() }
            })
        }
        // And one played on a TV: what it plays started, paused or stopped (the TV saves where it got to).
        .background { PlayingWatcher { await reloadShown() } }
        .titleSheet(Binding(get: { openTitle.map { TitleRef(id: $0) } }, set: { openTitle = $0?.id })) { TitleSheet(id: $0.id) }
        .closesWhenPageAsked { openTitle = nil }
        #if os(tvOS)
        .onChange(of: openTitle) { _, now in UserDefaults.standard.set(now, forKey: Self.keptTitleKey(place)) }
        .onAppear {
            if openTitle == nil, let kept = UserDefaults.standard.string(forKey: Self.keptTitleKey(place)), !kept.isEmpty {
                openTitle = kept
            }
        }
        // Home asked for from the Top Shelf: the title's page over this list closes, as the one over Watch does.
        .onChange(of: TVHomeAsked.shared.count) { _, _ in openTitle = nil }
        #endif
        #if os(iOS) || os(tvOS)
        .toolbar { filterMenu }
        #endif
        .task(id: "\(sort)|\(unwatched)|\(genre ?? "")|\(query)") {
            // Back on this page with nothing changed (another tab and back): what's shown stays where it was scrolled
            // to and is read again in place, instead of starting over from the first page.
            let key = "\(sort)|\(unwatched)|\(genre ?? "")|\(query)"
            if loaded, !items.isEmpty, key == shownKey {
                await reloadShown()
                return
            }
            // The first page at once; after that a moment's wait, so typing asks only for the newest choice.
            if loaded || !items.isEmpty || failed != nil {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }
            await load(more: false)
            if !Task.isCancelled { shownKey = key }
        }
        .onDisappear { warming?.cancel() }
    }

    /// One of the last tiles came into view: the next page is read now, before the bottom is reached.
    private func nearEnd(_ t: Title) {
        guard !loading, items.count < count, let i = items.lastIndex(where: { $0.id == t.id }), i >= items.count - 15 else { return }
        Task { await load(more: true) }
    }

    private func load(more: Bool) async {
        guard let c = WatchSources.current(fleet) else {
            // Said on the page (with Try Again), not behind a list read for other choices.
            if !more { items = []; count = 0; loaded = true }
            failed = TVError.notPaired.localizedDescription
            return
        }
        if more {
            guard !loading, items.count < count else { return }
        } else {
            generation += 1
            warming?.cancel()
        }
        let gen = generation
        loading = true
        defer { if gen == generation { loading = false } }
        do {
            let p = try await c.library(place: place, sort: sort, unwatched: unwatched, genre: genre, q: query, offset: more ? items.count : 0)
            guard gen == generation, !Task.isCancelled else { return }
            items = more ? items + p.items : p.items
            count = p.count
            genres = p.genres ?? genres
            rated = p.rated ?? rated
            failed = nil
            loaded = true
            if more { warm(p.items, c) }
        } catch {
            guard gen == generation, !Task.isCancelled else { return }
            if more {
                fleet.show(error)
            } else {
                // A new sort, filter or search that couldn't be read: said on the page, with Try Again. (The last
                // list stayed under it as if it matched, and scrolling asked for the next page from that list's end.)
                items = []
                count = 0
                loaded = true
                failed = error.localizedDescription
            }
        }
    }

    /// The page just read (below what's on screen): its posters are downloaded a few at a time, so they're there by the
    /// time it's scrolled to.
    private func warm(_ titles: [Title], _ c: any WatchSource) {
        #if os(tvOS)
        // The copies Apple TV's posters are drawn from (`tvLarge`).
        let urls = titles.compactMap { tvLarge(c.artURL($0.poster)) }
        #else
        let urls = titles.compactMap { c.artURL($0.poster) }
        #endif
        warming?.cancel()
        warming = Task(priority: .utility) {
            await withTaskGroup(of: Void.self) { g in
                for (i, u) in urls.enumerated() {
                    if i >= 3 { _ = await g.next() }
                    if Task.isCancelled { break }
                    g.addTask(priority: .utility) { await ImageStore.shared.prefetch(u) }
                }
            }
        }
    }

    /// Show (all or unwatched), sort and genre.
    private var filterMenu: some View {
        Menu {
            Picker("Show", selection: $unwatched) { Text("All").tag(false); Text("Unwatched").tag(true) }
            Picker("Sort By", selection: $sort) {
                Text("A–Z").tag("az"); Text("Recently Added").tag("recent"); Text("Newest").tag("newest")
                if rated { Text("Top Rated").tag("rated") }
            }
            Picker("Genre", selection: $genre) {
                Text("All Genres").tag(String?.none)
                ForEach(genres, id: \.self) { Text($0).tag(String?.some($0)) }
            }
        } label: { Image(systemName: "line.3.horizontal.decrease") }
        .accessibilityLabel("Filter and Sort")
    }

    /// Asks again for everything shown (a title was just marked watched), keeping the place in the list. A page at a
    /// time, as both libraries send at most 120 titles a page: asked for all of them at once, the list was cut to 120,
    /// and the grid jumped up from where it had been scrolled to.
    private func reloadShown() async {
        guard let c = WatchSources.current(fleet), !items.isEmpty else { return }
        generation += 1
        let gen = generation
        defer { if gen == generation { loading = false } }
        let want = max(60, items.count)
        var fresh: [Title] = []
        var total = count
        do {
            while fresh.count < want {
                let p = try await c.library(place: place, sort: sort, unwatched: unwatched, genre: genre, q: query,
                                            offset: fresh.count, limit: min(120, want - fresh.count))
                guard gen == generation else { return }
                fresh += p.items
                total = p.count
                if p.items.isEmpty || fresh.count >= p.count { break }
            }
            items = fresh
            count = total
        } catch {
            // The list stays as it was; the next scroll or filter asks again.
        }
    }
}

/// Search Movies and TV Shows: the Search tab's page on iPhone and iPad. Its field is on this page only
/// (`PhoneSearchField`): under the page's name on iPhone, right under the tabs on iPad. What's typed shows its
/// results here as shelves.
struct SearchPage: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.watchChanged) private var watchChanged
    #if os(iOS)
    /// What's typed in the page's search field (`PhoneSearchField`).
    private let search = PhoneSearch.shared
    #else
    @State private var query = ""
    #endif
    @State private var openTitle: String?
    /// Asked again (a result was marked watched).
    @State private var again = 0
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Namespace private var zoom
    /// The posters' width: as Watch's own (112 on iPhone; fitted to the page on iPad).
    @State private var posterWidth: CGFloat = 112
    #endif

    var body: some View {
        #if os(iOS)
        let query = search.query
        #endif
        ScrollView {
            WatchSearchResults(query: query, again: again).padding(.vertical)
        }
        #if os(iOS)
        // iPad: no name over the page (the tabs' magnifying glass is lit, or Search in their sidebar).
        .navigationTitle(UIDevice.current.userInterfaceIdiom == .pad ? "" : "Search")
        // The page's own field: under its name on iPhone, right under the tabs on iPad.
        .modifier(PhoneSearchField())
        // Scrolling the results puts the keyboard away.
        .scrollDismissesKeyboard(.immediately)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { w in fitPosters(w) }
        .environment(\.posterWidth, posterWidth)
        #else
        .navigationTitle("Search")
        .pageSearch(text: $query, prompt: "Movies and TV Shows")
        #endif
        // Before what follows, so a title's sheet has them too (marked watched there, the results are asked again).
        .titleSheet(Binding(get: { openTitle.map { TitleRef(id: $0) } }, set: { openTitle = $0?.id })) { (ref: TitleRef) in
            #if os(iOS)
            TitleSheet(id: ref.id).zoomDestination(ref.id, zoom)
            #else
            TitleSheet(id: ref.id)
            #endif
        }
        .closesWhenPageAsked { openTitle = nil }
        .environment(\.openTitle, OpenTitleAction(page: "search") { openTitle = $0 })
        #if os(iOS)
        .environment(\.zoomNamespace, zoom)
        #endif
        .environment(\.watchChanged, WatchChanged(page: "search") { key in
            watchChanged(removed: key)
            again += 1
        })
    }

    #if os(iOS)
    /// Posters as wide as Watch's: on iPad about 160 points each, as many as fit the page; 112 on iPhone.
    private func fitPosters(_ w: CGFloat) {
        guard sizeClass == .regular else { if posterWidth != 112 { posterWidth = 112 }; return }
        let fit = fittedPosterWidth(w, target: 160)
        if abs(fit - posterWidth) > 0.5 { posterWidth = fit }
    }
    #endif
}

#if os(iOS)
/// The Search tab's field, on this page only. On iPhone it's the page's search field, under its name, always showing.
/// On iPad it's a field of the page's own, right under the tabs, which stay where they are: iPadOS puts a search
/// field that's being typed in where the tabs were, with nothing left to go back to them with. It takes the keyboard
/// as the page opens (the magnifying glass in the tabs goes straight to typing).
private struct PhoneSearchField: ViewModifier {
    @Bindable private var search = PhoneSearch.shared
    @FocusState private var typing: Bool
    @Environment(\.tabBarPlacement) private var tabs

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            content
                .safeAreaInset(edge: .top, spacing: 0) { field }
                .navigationBarTitleDisplayMode(.inline)
                // The tabs along the top are the page's top bar. With the tabs in their sidebar (or along the bottom
                // of a narrow window) that bar would be an empty row over the field: left out.
                .toolbar(tabs == .sidebar || tabs == .bottomBar ? .hidden : .automatic, for: .navigationBar)
                .task {
                    guard search.query.isEmpty else { return }
                    // Once the page is up: asked for as it appears, the field isn't there yet to take it.
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    if !Task.isCancelled { typing = true }
                }
        } else {
            content
                .searchable(text: $search.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Movies and TV Shows")
                .autocorrectionDisabled()
        }
    }

    /// iPad's field: what's typed, with a button that clears it.
    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Movies and TV Shows", text: $search.query)
                .focused($typing)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !search.query.isEmpty {
                Button {
                    search.query = ""
                    typing = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .glass(Capsule(), interactive: false)
        // A tap anywhere on it starts typing.
        .contentShape(Capsule())
        .onTapGesture { typing = true }
        .frame(maxWidth: 560)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }
}
#endif

/// What [query] finds in Movies and TV Shows, as shelves (or why nothing came back). Opening a title is the page's
/// (its `openTitle`). [again]: asked again when it changes.
struct WatchSearchResults: View {
    @Environment(Fleet.self) private var fleet
    var query: String
    var again = 0
    /// The results shown, and what was typed for them (while the next are asked for, these stay up; "No Results" is
    /// said only of what's typed now).
    @State private var r: SearchResults?
    @State private var rFor = ""
    @State private var failed: String?
    /// Try Again pressed.
    @State private var retry = 0

    /// What's typed, with nothing to look for (spaces only) as nothing typed.
    private var typed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        // Worked out once: the tiles are handed their posters' addresses.
        let client = WatchSources.current(fleet)
        VStack(alignment: .leading, spacing: 26) {
            if !typed.isEmpty, let failed {
                VStack(spacing: 14) {
                    EmptyState(symbol: "wifi.exclamationmark", title: "Can’t Search", message: failed)
                    Button("Try Again") { retry += 1 }.buttonStyle(.glass)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 60)
            } else if let r, !typed.isEmpty, !(r.movies.isEmpty && r.shows.isEmpty) {
                let sections = r.first == "shows" ? [("TV Shows", r.shows), ("Movies", r.movies)] : [("Movies", r.movies), ("TV Shows", r.shows)]
                ForEach(sections, id: \.0) { name, list in
                    if !list.isEmpty { ShelfRow(name) { ForEach(list) { PosterTile(title: $0, poster: client?.artURL($0.poster)) } } }
                }
            } else if r != nil, !typed.isEmpty, rFor == typed {
                EmptyState(symbol: "magnifyingglass", title: "No Results", message: "Nothing in Movies or TV Shows matches “\(typed)”.")
                    .padding(.top, 60)
            } else if typed.isEmpty {
                EmptyState(symbol: "magnifyingglass", title: "Search the Library", message: "Find a film or show in Movies and TV Shows.").padding(.top, 60)
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
            }
        }
        .task(id: "\(typed)|\(again)|\(retry)") {
            let q = typed
            guard !q.isEmpty else { r = nil; rFor = ""; failed = nil; return }
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            guard let c = WatchSources.current(fleet) else { failed = TVError.notPaired.localizedDescription; return }
            do {
                let found = try await c.search(q)
                guard !Task.isCancelled else { return }
                r = found
                rFor = q
                failed = nil
            } catch {
                // Never an empty page that looks like "no results" when the TV didn't answer.
                if !Task.isCancelled { failed = error.localizedDescription }
            }
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// Watch while the library loads: the billboard and two shelves as soft shimmering shapes.
struct WatchPlaceholder: View {
    var body: some View {
        #if os(tvOS)
        // Apple TV: two rows of its own posters, under where the banner will be. (The phone's shapes were drawn
        // there: a billboard taller than the screen.)
        VStack(alignment: .leading, spacing: 28) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 40) {
                    Placeholder(corner: 8).frame(width: 320, height: 38)
                    HStack(spacing: TVWatch.gap) {
                        ForEach(0..<6, id: \.self) { _ in Placeholder().frame(width: TVWatch.poster, height: TVWatch.poster * 1.5) }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .padding(.top, TVWatch.postersTop)
        .shimmer()
        .accessibilityLabel("Loading")
        #else
        VStack(alignment: .leading, spacing: 26) {
            Placeholder(corner: 0).aspectRatio(0.82, contentMode: .fit).frame(maxWidth: .infinity)
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    Placeholder(corner: 6).frame(width: 170, height: 22)
                    HStack(spacing: 10) { ForEach(0..<4, id: \.self) { _ in Placeholder().frame(width: 112, height: 168) } }
                }
                .padding(.horizontal, 20)
            }
        }
        .shimmer()
        .accessibilityLabel("Loading")
        #endif
    }
}


/// The banner's five and the rows for each list, kept until the list (or what's in Continue Watching) changes. Worked
/// out off the main thread as the page takes a new list or Continue Watching (`make`), so its body only reads them;
/// worked out there only when something else changed them (a new day).
@MainActor
final class ShelfCache {
    struct Worked {
        var featured: [Title]; var rows: [(name: String, genre: String?, titles: [Title])]
        /// Each title's wide picture, by title (Continue Watching's stills).
        var wide: [String: String] = [:]
    }
    /// What each place's were worked out from.
    private struct Made {
        var titles: [Title]; var shown: Set<String>; var day: Int; var value: Worked
    }
    private var made: [String: Made] = [:]

    private static var today: Int { Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0 }

    /// Worked out again when anything about a title changes (a poster, a rating), not only the list's length.
    func get(place: String, titles: [Title], shown: Set<String>) -> Worked {
        let day = Self.today
        if let m = made[place], m.day == day, m.shown == shown, m.titles == titles { return m.value }
        let value = Self.work(place: place, titles: titles, shown: shown)
        made[place] = Made(titles: titles, shown: shown, day: day, value: value)
        return value
    }

    /// [place]'s worked out ahead, off the main thread, for the list and Continue Watching about to be shown.
    func make(place: String, titles: [Title], shown: Set<String>) async {
        let day = Self.today
        if let m = made[place], m.day == day, m.shown == shown, m.titles == titles { return }
        let value = await Task.detached(priority: .userInitiated) { Self.work(place: place, titles: titles, shown: shown) }.value
        made[place] = Made(titles: titles, shown: shown, day: day, value: value)
    }

    nonisolated private static func work(place: String, titles: [Title], shown: Set<String>) -> Worked {
        var value = Worked(featured: WatchRows.featured(titles, section: place), rows: WatchRows.rows(titles, shown: shown))
        value.wide = Dictionary(titles.compactMap { t in t.backdrop.map { (t.id, $0) } }, uniquingKeysWith: { first, _ in first })
        return value
    }
}

/// Each library's titles (the banner's and the rows' source) as Watch last read them, kept on disk in the Watch
/// folder (Application Support; Caches on Apple TV), which an app update leaves alone. Watch opens with its rows from
/// here at once and reads them again behind them, instead of waiting for the whole library, a page at a time.
final class ShelfStore: @unchecked Sendable {
    static let shared = ShelfStore()

    private struct Kept: Codable {
        var lists: [String: [Title]] = [:]
        /// The keys, the newest last (only the last few libraries are kept).
        var order: [String] = []
    }
    private let file = watchFile("shelves.json")
    private let lock = NSLock()
    private var kept = Kept()
    private var reading: Task<Void, Never>?

    /// Starts reading the file in the background, as the app opens.
    static func prewarm() { _ = shared.read() }

    private func read() -> Task<Void, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let reading { return reading }
        let file = self.file
        let t = Task.detached(priority: .userInitiated) { [self] in
            guard let d = try? Data(contentsOf: file, options: .mappedIfSafe),
                  let k = try? JSONDecoder().decode(Kept.self, from: d) else { return }
            merge(k)
        }
        reading = t
        return t
    }

    /// What was on disk, under anything kept since the app opened (that's newer).
    private func merge(_ k: Kept) {
        lock.lock()
        defer { lock.unlock() }
        for key in k.order.reversed() where kept.lists[key] == nil {
            guard let list = k.lists[key] else { continue }
            kept.lists[key] = list
            kept.order.insert(key, at: 0)
        }
    }

    private func get(_ key: String) -> [Title]? {
        lock.lock()
        defer { lock.unlock() }
        return kept.lists[key]
    }

    /// [place]'s titles from [source] as last kept (read off the main thread).
    func titles(source: String, place: String) async -> [Title]? {
        await read().value
        return get(source + "|" + place)
    }

    /// Keeps [titles] for next time (written in the background, only when they changed).
    func keep(_ titles: [Title], source: String, place: String) {
        let key = source + "|" + place
        lock.lock()
        if kept.lists[key] == titles { lock.unlock(); return }
        kept.lists[key] = titles
        kept.order.removeAll { $0 == key }
        kept.order.append(key)
        while kept.order.count > 6 { kept.lists[kept.order.removeFirst()] = nil }
        let snapshot = kept
        lock.unlock()
        DiskWriter.write(snapshot, to: file)
    }
}

/// Watch's first pictures fetched while the app opens (when the library the app keeps is Watch's own): the titles at
/// the top and Continue Watching on disk, and the first few posters ready to draw, so Watch opens with its pictures.
@MainActor
enum WatchPrefetch {
    private static var done = false

    static func start(_ fleet: Fleet) {
        guard !done, !Demo.isOn else { return }
        done = true
        ShelfStore.prewarm()
        Task {
            // The Drive library (and the Apple TV, which uses it whenever it's signed in): the banner's first picture
            // and the first row's posters from the rows kept last time.
            if WatchSources.usesDrive {
                await warmKept(source: DriveLibrary.shared.sourceID, client: DriveLibrary.shared)
                return
            }
            // The library comes with the TVs' first answers: a little while at most.
            for _ in 0..<40 where fleet.library == nil { try? await Task.sleep(nanoseconds: 500_000_000) }
            guard let h = fleet.library, let client = WatchSources.current(fleet),
                  fleet.libraryFrom == client.sourceID else { return }
            let continuing = (h.continue ?? []).prefix(8).compactMap { client.artURL($0.poster) }
            let top = (h.featured ?? []).prefix(3).compactMap { client.artURL($0.backdrop ?? $0.poster) }
            let recent = (h.recent ?? []).prefix(12).compactMap { client.artURL($0.poster) }
            // The ones seen first, ready to draw; the rest only downloaded.
            for u in continuing.prefix(6) { _ = await ImageStore.shared.image(u, maxPixel: 512) }
            if let first = top.first { _ = await ImageStore.shared.image(first, maxPixel: 1800) }
            for u in Array(continuing.dropFirst(6)) + Array(top.dropFirst()) + recent { await ImageStore.shared.prefetch(u) }
            await warmKept(source: client.sourceID, client: client)
        }
    }

    /// The section Watch opens on, from the rows kept last time: its banner's first picture and the first row's
    /// first posters ready to draw, the rest of that row downloaded.
    private static func warmKept(source: String, client: any WatchSource) async {
        let place = UserDefaults.standard.string(forKey: "watch.section") == "shows" ? "shows" : "movies"
        guard let titles = await ShelfStore.shared.titles(source: source, place: place), !titles.isEmpty else { return }
        // The banner's first title and the first row's, picked off the main thread: arranging the whole list into its
        // rows (every genre's) for the one row it needs held the main thread a second after the app opened.
        let picked = await Task.detached(priority: .userInitiated) {
            (banner: WatchRows.featured(titles, section: place).first, row: Array((WatchRows.rows(titles).first?.titles ?? []).prefix(14)))
        }.value
        let banner = picked.banner.flatMap { client.artURL($0.backdrop ?? $0.poster) }
        #if os(tvOS)
        // Apple TV: the copies its posters are drawn from (`tvLarge`), made ready at the size they're drawn at on a
        // 4K screen, and the banner's picture at the size its banner asks for.
        let first = picked.row.compactMap { tvLarge(client.artURL($0.poster)) }
        if let banner { _ = await ImageStore.shared.image(banner, maxPixel: 2400) }
        for u in first.prefix(6) { _ = await ImageStore.shared.image(u, maxPixel: 1024) }
        #else
        let first = picked.row.compactMap { client.artURL($0.poster) }
        if let banner { _ = await ImageStore.shared.image(banner, maxPixel: 1800) }
        for u in first.prefix(6) { _ = await ImageStore.shared.image(u, maxPixel: 512) }
        #endif
        for u in first.dropFirst(6) { await ImageStore.shared.prefetch(u) }
    }
}


#if os(macOS)
/// Whether Watch's row in the Mac's top bar (Movies | TV Shows, search, the TV) is faded away: it goes as the page
/// scrolls down and comes back as it scrolls up or nears the top. Only set when that changes, so the bar isn't
/// drawn again while scrolling.
@Observable @MainActor
final class MacWatchScroll {
    static let shared = MacWatchScroll()
    private(set) var barHidden = false
    /// How far the page has gone in one direction (down positive), since it last turned.
    @ObservationIgnored private var travel: CGFloat = 0

    func follow(from old: CGFloat, to new: CGFloat) {
        // Near the top: always there.
        if new < 40 { travel = 0; set(false); return }
        let step = new - old
        guard step != 0 else { return }
        if (step > 0) != (travel > 0) { travel = 0 }
        travel += step
        if travel > 24 { set(true) } else if travel < -24 { set(false) }
    }

    func reset() {
        travel = 0
        set(false)
    }

    private func set(_ hidden: Bool) {
        guard hidden != barHidden else { return }
        withAnimation(.smooth(duration: 0.3)) { barHidden = hidden }
    }
}
#endif

/// Fetches a shelf's posters ahead of being scrolled to, a few at a time, onto disk (not into memory).
enum ShelfWarmer {
    static func warm(_ urls: [URL]) async {
        #if os(tvOS)
        // The copies Apple TV's posters are drawn from (`tvLarge`).
        let urls = urls.map { tvLarge($0) ?? $0 }
        #endif
        await withTaskGroup(of: Void.self) { g in
            for (i, u) in urls.enumerated() {
                if i >= 3 { _ = await g.next() }
                if Task.isCancelled { break }
                g.addTask(priority: .utility) { await ImageStore.shared.prefetch(u) }
            }
        }
    }
}
