import Foundation

/// The LG TVs take a new build with the rest of the family, with no button: a Mac that can reach the TV over SSH
/// (the Mac Studio, whose updater reopens this app with every release) installs it by itself, as it installs the
/// iPhones' and the Apple TVs' apps. Each look at the releases (half a minute after the app opens, then every ten
/// minutes) ends with this. Between those, every half minute, a TV that was off is noticed coming on
/// (`lookForLGJustOn`): a build that waited for it goes on then, not at the next look. The Mac Studio puts it on;
/// another Mac that can get into the TV waits two minutes first, and so finds it done.
///
/// What it did, and why it couldn't, is written to ~/Library/Logs/Woodruff Family/lg-updates.log on that Mac.
public enum WebOSAutoUpdate {
    /// What this Mac remembers of installing on one TV.
    public struct Tried: Codable, Equatable, Sendable {
        public var tag: String
        public var tries: Int
        public var at: Date
        /// The TV said this build was installed: it isn't put on again, whatever version the TV goes on reporting.
        public var done: Bool?
        public init(tag: String, tries: Int, at: Date, done: Bool? = nil) { self.tag = tag; self.tries = tries; self.at = at; self.done = done }
    }

    /// A build that didn't go on is tried again after an hour, and after four tries twice a day: it never gives up,
    /// so a TV whose way in is put right gets the build without anyone pressing anything. A newer build starts afresh.
    static let again: TimeInterval = 3600
    static let later: TimeInterval = 12 * 3600
    static let most = 4

    /// Whether to try the build [tag] on a TV now, given what was tried there before.
    public static func due(_ tried: Tried?, tag: String, now: Date) -> Bool {
        guard let tried, tried.tag == tag else { return true }
        if tried.done == true { return false }
        return now.timeIntervalSince(tried.at) >= (tried.tries < most ? again : later)
    }

    /// What's remembered for a TV once a try at the build [tag] is counted, on top of what was tried there before
    /// ([tried]). A try that turns out not to be one (a film started while the package came down, or another Mac put
    /// the build on then, and the TV was left alone) is taken back by keeping [tried] as it was: the TV is seen to at
    /// the next look, not an hour on.
    public static func counted(_ tried: Tried?, tag: String, now: Date) -> Tried {
        let before = tried.flatMap { $0.tag == tag ? $0.tries : nil } ?? 0
        return Tried(tag: tag, tries: before + 1, at: now)
    }

    /// Whether to look at a TV whose Woodruff doesn't answer over SSH now, given when it was last looked at for this
    /// build ([last]): at once for a new build, then once an hour (each look can wait on every way in, and a TV that's
    /// simply off answers none of them).
    public static func lookDue(_ last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= again || now < last
    }

    /// Whether an LG TV that doesn't answer may be behind the build [newest], going by the version this Mac last saw
    /// it run ([lastKnown], or what was read on the TV over SSH). One this Mac never saw answer may be: it's looked at
    /// over SSH, where its version is read.
    public static func mayBeBehind(lastKnown: String?, newest: WoodruffVersion?) -> Bool {
        guard let newest else { return false }
        guard let last = WoodruffVersion(lastKnown) else { return true }
        return last < newest
    }

    /// The version in an app's appinfo.json as the TV has it ([text]); nil when there's none to read.
    public static func version(inAppInfo text: String) -> String? {
        guard let line = text.range(of: #""version"\s*:\s*"[0-9][0-9.]*""#, options: .regularExpression),
              let number = text[line].range(of: #"[0-9][0-9.]*"#, options: .regularExpression) else { return nil }
        return String(text[line][number])
    }

    /// Where to knock to learn whether a TV is on at all (its SSH ports, each once): one quick connection each, with no
    /// sign-in, where a look over SSH waits on every way in.
    public static func knocks(_ ways: [WebOSSSH]) -> [Knock] {
        var out: [Knock] = []
        for w in ways where !w.host.isEmpty {
            let k = Knock(host: w.host, port: w.port)
            if !out.contains(k) { out.append(k) }
        }
        return out
    }

    public struct Knock: Hashable, Sendable {
        public var host: String
        public var port: Int
    }

    /// The half-minute look's memory of which TVs are on: each one found on, with how many looks in a row have missed
    /// it since. [on]: those found on now. Gives what to remember, and which have just come on (they weren't
    /// remembered). One is forgotten only after [gone] misses in a row, so a TV whose Wi‑Fi loses a knock isn't taken
    /// for switched off and on again.
    public static func cameOn(_ on: Set<String>, remembered: [String: Int], gone: Int = 3) -> (remembered: [String: Int], came: Set<String>) {
        var next: [String: Int] = [:]
        for (id, misses) in remembered where !on.contains(id) && misses + 1 < gone { next[id] = misses + 1 }
        for id in on { next[id] = 0 }
        return (next, on.subtracting(remembered.keys))
    }

    /// How long a Mac waits before it sees to an LG TV that has just come on. The Mac Studio (the updater's hub: [hub])
    /// goes at once. Any other Mac waits two minutes: by then the Mac Studio has put a waiting build on, and this Mac
    /// finds the TV up to date and leaves it. (Every Mac that could get into the TV went within the same half minute,
    /// and it took the build twice.) A Mac whose updater isn't set up waits like the others.
    public static func justOnWait(hub: Bool) -> TimeInterval { hub ? 0 : 120 }

    /// The ways in to try, in order: the one saved for the TV, then each address it's known at, as a rooted TV and as
    /// one in Developer Mode, with the keys this Mac has (the saved key, or ~/.ssh/tv_webos, webos_tv, lgtv_webos).
    public static func ways(saved: WebOSSSH?, hosts: [String?]) -> [WebOSSSH] {
        var out: [WebOSSSH] = []
        if let saved, !saved.host.isEmpty { out.append(saved) }
        for host in hosts {
            guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else { continue }
            for mode in [WebOSSSH.Mode.root, .developerMode] {
                let way = WebOSSSH(host: host, mode: mode, keyPath: saved?.keyPath ?? "")
                if !out.contains(where: { $0.host == way.host && $0.mode == way.mode }) { out.append(way) }
            }
        }
        return out
    }
}

#if os(macOS)
extension WebOSAutoUpdate {
    static let key = "webos.autoUpdate.2"
    /// Each LG TV's version as this Mac last saw it (its id → "2.0.61").
    static let versionsKey = "webos.lastVersions"
    @MainActor static var running = false
    @MainActor static var saidNoReleases = false
    /// What was said once already since the app opened (a TV that's off, or whose address isn't known).
    @MainActor static var saidOnce: Set<String> = []
    /// When each TV whose Woodruff doesn't answer was last looked at over SSH, for each build (its id and the tag).
    @MainActor static var lookedOverSSH: [String: Date] = [:]
    /// The TVs found on at the last half-minute looks (`lookForLGJustOn`, `cameOn`): one that isn't among them has
    /// just come on.
    @MainActor static var foundOn: [String: Int] = [:]
    @MainActor static var lookingForOn = false

    /// A line for this Mac's log of LG updates.
    static func say(_ line: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Woodruff Family", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("lg-updates.log")
        guard let data = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n".data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            // Kept short: started again once it's past a megabyte.
            if let size = try? handle.seekToEnd(), size > 1 << 20 { try? handle.truncate(atOffset: 0) }
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: file)
        }
    }
}

extension Fleet {
    /// Installs the newest LG build on each LG TV that's behind and not in the middle of a film. One whose Woodruff
    /// doesn't answer is looked at over SSH too: a build whose service doesn't start leaves the TV that way, and only
    /// the next build puts it right. Where the TV lets this Mac in and Woodruff's service doesn't answer on the TV
    /// either, the build goes on there without opening Woodruff.
    public func updateWebOSTVs() async {
        guard !Demo.isOn, !WebOSAutoUpdate.running else { return }
        let lg = tvs.filter { platform(of: $0) == .webOS && !$0.isUnpaired }
        guard !lg.isEmpty else { return }
        guard let release = latest[.webOS] else {
            // The LG app's releases are private: without a token here this Mac can't see them.
            if !WebOSAutoUpdate.saidNoReleases {
                WebOSAutoUpdate.saidNoReleases = true
                WebOSAutoUpdate.say("The LG app's releases can't be read from this Mac: \(releaseErrors[.webOS] ?? "no answer yet").")
            }
            return
        }
        let tag = release.tag_name
        // Each TV's version as this Mac last saw it. This app is opened again with every release, and a TV that hasn't
        // answered since has no version here: it was never taken for behind, so it was never looked at over SSH, and
        // an LG whose Woodruff had stopped stayed on its old build with nothing in the log to say why.
        var versions: [String: String] = Saved.load(WebOSAutoUpdate.versionsKey) ?? [:]
        var learned = false
        for tv in lg { if let v = tv.version, versions[tv.id] != v { versions[tv.id] = v; learned = true } }
        if learned { Saved.save(WebOSAutoUpdate.versionsKey, versions) }
        func behind(_ tv: FleetTV) -> Bool { webOSBehind(tv, versions: versions, newest: release.version) }
        let waiting = lg.filter { $0.playing == nil && behind($0) }
        // Up to date as far as this Mac knows, and not answering: Woodruff's service there may have stopped.
        let stopped = lg.filter { !$0.online && !behind($0) }
        WebOSAutoUpdate.running = true
        defer { WebOSAutoUpdate.running = false }
        guard !waiting.isEmpty,
              let asset = release.assets.first(where: { $0.name == "woodruff-family.ipk" }) ?? release.assets.first(where: { $0.name.hasSuffix(".ipk") }) else {
            await wakeStopped(stopped)
            return
        }
        var tried: [String: WebOSAutoUpdate.Tried] = Saved.load(WebOSAutoUpdate.key) ?? [:]
        var ipk: URL?
        // This look's copy of the package goes once it's done (each download has a folder of its own).
        defer { if let ipk { ReleaseFeed.discard(ipk) } }
        var installed = false
        func countTry(_ id: String) {
            tried[id] = WebOSAutoUpdate.counted(tried[id], tag: tag, now: Date())
            Saved.save(WebOSAutoUpdate.key, tried)
        }
        for tv in waiting {
            guard WebOSAutoUpdate.due(tried[tv.id], tag: tag, now: Date()) else { continue }
            // What was tried here before this look: put back when the TV is left alone for a film (below).
            let triedBefore = tried[tv.id]
            let name = tv.name
            let known = extras[tv.id]
            let off = !tv.online
            // Which build it has isn't known here: it never answered this Mac since versions were kept.
            let unseen = tv.version == nil && versions[tv.id] == nil
            if off {
                let look = tv.id + " " + tag
                guard WebOSAutoUpdate.lookDue(WebOSAutoUpdate.lookedOverSSH[look], now: Date()) else { continue }
                WebOSAutoUpdate.lookedOverSSH[look] = Date()
            }
            var ways = waysIn(to: tv)
            if ways.isEmpty && !off {
                // Its address isn't known here yet (a TV another TV passes on): the home network is asked for it now.
                await scanNetwork()
                ways = waysIn(to: tv)
            }
            guard !ways.isEmpty else {
                // Not counted as a try: it's looked for again at the next look, ten minutes on.
                if WebOSAutoUpdate.saidOnce.insert("address " + tv.id + tag).inserted {
                    WebOSAutoUpdate.say("\(name): \(tag) is waiting, but this Mac can't find the TV's address. Save it on the TV's page here (Install Updates from This Mac).")
                }
                continue
            }
            // A TV that's on counts a try now, so one that lets this Mac in no way waits an hour. One whose Woodruff
            // doesn't answer counts one only once something goes on it: a TV that's simply off isn't a try.
            if !off { countTry(tv.id) }
            var way: WebOSSSH?
            var refused: [String] = []
            for w in ways {
                if let why = await WebOSInstaller.test(w) { refused.append("\(w.user)@\(w.host):\(w.port): \(why)") } else { way = w; break }
            }
            guard let way else {
                if !off {
                    WebOSAutoUpdate.say("\(name): \(tag) is waiting, but the TV let this Mac in no way. " + refused.joined(separator: " | "))
                } else if WebOSAutoUpdate.saidOnce.insert("off " + tv.id + tag).inserted {
                    WebOSAutoUpdate.say(unseen
                        ? "\(name): this Mac hasn't seen which build it has, and it's off or out of reach now (Woodruff doesn't answer, nor does SSH). It's looked at again every hour and as soon as it's on, and gets \(tag) if it's behind."
                        : "\(name): \(tag) is waiting for it. It's off or out of reach now, and gets it within a minute or two of being on.")
                }
                continue
            }
            // Another Mac may have put it on meanwhile, or a film may have started.
            await refresh()
            guard let fresh = tvs.first(where: { $0.id == tv.id }), fresh.playing == nil, behind(fresh) else { continue }
            if fresh.online {
                // Back on meanwhile: a try, as for any TV that's on.
                if off { countTry(tv.id) }
            } else {
                // It was on a moment ago: left for the next look.
                guard off else { continue }
                // What's on the TV, read there: the version this Mac last saw may be old, or it never saw one.
                if let has = await WebOSInstaller.installedVersion(way) {
                    if versions[tv.id] != has { versions[tv.id] = has; Saved.save(WebOSAutoUpdate.versionsKey, versions) }
                    if !WebOSAutoUpdate.mayBeBehind(lastKnown: has, newest: release.version) {
                        if WebOSAutoUpdate.saidOnce.insert("has " + tv.id + tag).inserted {
                            WebOSAutoUpdate.say("\(name): it has \(has) already (read on the TV over SSH), so \(tag) isn't put on. Woodruff there doesn't answer this Mac.")
                        }
                        continue
                    }
                }
                // Its service may not start (a build that broke it). Unless it answers on the TV itself (then the TV is
                // fine, only out of this Mac's reach), the build goes on, and Woodruff isn't opened.
                if await WebOSInstaller.serviceAnswers(way) {
                    if WebOSAutoUpdate.saidOnce.insert("answers " + tv.id + tag).inserted {
                        WebOSAutoUpdate.say("\(name): \(tag) is waiting. Woodruff answers on the TV but not to this Mac, so it's left as it is.")
                    }
                    continue
                }
                WebOSAutoUpdate.say("\(name): Woodruff doesn't answer there, but SSH does (\(way.user)@\(way.host)): putting \(tag) on without opening Woodruff.")
                countTry(tv.id)
            }
            do {
                if ipk == nil { ipk = try await ReleaseFeed(token: githubToken).download(asset) }
                guard let ipk else { continue }
                // A film may have started while the package came down (someone who has just switched the TV on picks
                // one then), or another Mac may have put the build on: looked at once more, and left alone if so.
                // That was no try: what was counted above is put back, so a TV left for a film is seen to at the next
                // look once nothing plays there, not an hour on.
                await refresh()
                guard let still = tvs.first(where: { $0.id == tv.id }), still.playing == nil, behind(still) else {
                    tried[tv.id] = triedBefore
                    Saved.save(WebOSAutoUpdate.key, tried)
                    continue
                }
                // Woodruff is opened again only where it was in front: nobody is taken off another app or input.
                try await WebOSInstaller.install(ipk, on: way, launch: fresh.online && fresh.onScreen) { line in WebOSAutoUpdate.say("\(name): \(line)") }
                // Saved with the TV's details where this Mac has them; never made for a TV here (they travel between the
                // family's devices, and a copy made here would replace what the others saved for it). Found again otherwise.
                if known != nil, known?.ssh != way { adjustExtras(tv.id) { $0.ssh = way } }
                tried[tv.id]?.done = true
                Saved.save(WebOSAutoUpdate.key, tried)
                WebOSAutoUpdate.say("\(name): \(tag) went on by itself (\(way.user)@\(way.host)).")
                installed = true
            } catch {
                WebOSAutoUpdate.say("\(name): \(tag) didn't go on: \(error.localizedDescription)")
            }
        }
        if installed {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            await refresh()
        }
        await wakeStopped(stopped)
    }

    /// Whether an LG TV is behind [newest]: by the version it reports, or (one that doesn't answer) by the one this Mac
    /// last saw it run.
    private func webOSBehind(_ tv: FleetTV, versions: [String: String], newest: WoodruffVersion?) -> Bool {
        tv.version != nil ? isBehind(tv) : !tv.online && WebOSAutoUpdate.mayBeBehind(lastKnown: versions[tv.id], newest: newest)
    }

    /// Every half minute, between the looks at the releases: an LG TV that has just come on is seen to now. One with
    /// a build waiting gets it within a minute or so of being switched on (it waited for the ten-minute look, and a TV
    /// whose Woodruff hadn't started yet for its hourly look over SSH); one that's up to date has Woodruff's service
    /// asked for, so it listens for the doorbell again. A TV whose Woodruff doesn't answer is knocked at on its SSH
    /// ports (`WebOSAutoUpdate.knocks`: no sign-in, a second and a half at most, and nothing that turns a TV on).
    /// Only a TV coming on starts anything: one that stays on, or stays off, costs those knocks and no more.
    /// The Mac Studio (`isUpdaterHub`) sees to it at once, any other Mac two minutes later
    /// (`WebOSAutoUpdate.justOnWait`), so the TV doesn't take the same build from two Macs.
    public func lookForLGJustOn() async {
        guard !Demo.isOn, !WebOSAutoUpdate.running, !WebOSAutoUpdate.lookingForOn, let release = latest[.webOS] else { return }
        let lg = tvs.filter { platform(of: $0) == .webOS && !$0.isUnpaired }
        guard !lg.isEmpty else { return }
        WebOSAutoUpdate.lookingForOn = true
        let tag = release.tag_name
        let versions: [String: String] = Saved.load(WebOSAutoUpdate.versionsKey) ?? [:]
        var on: Set<String> = []
        for tv in lg {
            if tv.online { on.insert(tv.id); continue }
            let knocks = WebOSAutoUpdate.knocks(waysIn(to: tv))
            let answered = await withTaskGroup(of: Bool.self) { group -> Bool in
                for k in knocks {
                    group.addTask {
                        if case .answers = await NetProbe.check(host: k.host, port: UInt16(clamping: k.port), timeout: 1.5) { return true }
                        return false
                    }
                }
                var any = false
                for await yes in group where yes { any = true }
                return any
            }
            if answered { on.insert(tv.id) }
        }
        let (remembered, came) = WebOSAutoUpdate.cameOn(on, remembered: WebOSAutoUpdate.foundOn)
        WebOSAutoUpdate.foundOn = remembered
        WebOSAutoUpdate.lookingForOn = false
        // Something to do only for one that's behind, or whose Woodruff doesn't answer though the TV is on.
        let wanted = lg.filter { came.contains($0.id) && $0.playing == nil && (!$0.online || webOSBehind($0, versions: versions, newest: release.version)) }
        guard !wanted.isEmpty else { return }
        // The Mac Studio goes first. Any other Mac waits two minutes here (`justOnWait`): the look below then finds
        // the TV up to date, and leaves it. The half-minute looks go on meanwhile: this one holds nothing up.
        let wait = WebOSAutoUpdate.justOnWait(hub: isUpdaterHub)
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        // A look is under way already (it may be past this TV): seen coming on again at the next half minute.
        guard !WebOSAutoUpdate.running else {
            for tv in wanted { WebOSAutoUpdate.foundOn[tv.id] = nil }
            return
        }
        for tv in wanted {
            // Looked at over SSH now, not at its hourly turn.
            WebOSAutoUpdate.lookedOverSSH[tv.id + " " + tag] = nil
            WebOSAutoUpdate.lookedOverSSH["wake " + tv.id] = nil
        }
        await updateWebOSTVs()
    }

    /// LG TVs that are up to date but don't answer: where a TV lets this Mac in over SSH, webOS is asked for
    /// Woodruff's service there (luna's ping, which starts one that had stopped), so it listens for the doorbell again
    /// without anyone opening Woodruff. Once an hour for each TV: one that's simply off answers no way in, and each
    /// way is waited on. Woodruff isn't opened, and nothing is put on the TV.
    private func wakeStopped(_ stopped: [FleetTV]) async {
        for tv in stopped {
            let look = "wake " + tv.id
            guard WebOSAutoUpdate.lookDue(WebOSAutoUpdate.lookedOverSSH[look], now: Date()) else { continue }
            WebOSAutoUpdate.lookedOverSSH[look] = Date()
            var way: WebOSSSH?
            for w in waysIn(to: tv) {
                if await WebOSInstaller.test(w) == nil { way = w; break }
            }
            // It may have answered meanwhile.
            guard let way, let fresh = tvs.first(where: { $0.id == tv.id }), !fresh.online else { continue }
            let answers = await WebOSInstaller.serviceAnswers(way)
            if WebOSAutoUpdate.saidOnce.insert("wake \(tv.id) \(answers)").inserted {
                WebOSAutoUpdate.say("\(tv.name): Woodruff didn't answer this Mac, but the TV let it in (\(way.user)@\(way.host)). "
                    + (answers ? "Its service answers on the TV now: webOS starts it when asked, if it had stopped." : "Its service doesn't answer on the TV either."))
            }
        }
    }

    /// The ways in to [tv] from here: the one saved for it, then every address it's known at (its remote's, its own
    /// where it's paired here, where it last answered, and where the search of the home network found it).
    private func waysIn(to tv: FleetTV) -> [WebOSSSH] {
        let known = extras[tv.id]
        // The search names each TV by its manifest: the name set on the TV itself, or the app's own ("Woodruff Family")
        // while it has none and calls itself "LG TV". It was matched with the name shown here (Elliot's Room), which an
        // LG with no name of its own never has there. (The search has no ids: each is "lan-" and its address.)
        let own = hub(tv.id)?.name ?? tv.name
        var names = [own, tv.name]
        if hub(tv.id) == nil || own.caseInsensitiveCompare("LG TV") == .orderedSame { names.append("Woodruff Family") }
        let found: [String?] = lanFound.filter { f in names.contains { $0.caseInsensitiveCompare(f.name) == .orderedSame } }.map(\.host)
        let hosts: [String?] = [known?.ssh?.host, known?.lgHost, hub(tv.id)?.connection.base.host, known?.lastHost, tv.foundAt?.host] + found
        return WebOSAutoUpdate.ways(saved: known?.ssh, hosts: hosts)
    }
}
#endif
