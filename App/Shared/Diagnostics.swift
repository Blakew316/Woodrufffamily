import Foundation
#if !os(tvOS)
import MetricKit
#endif
import WoodruffKit

/// Crashes, freezes and slow launches as Apple reports them (MetricKit, about once a day): each kept in full on this
/// device, summed up in a few lines that travel with the family's settings, and written on every Mac to
/// ~/Library/Logs/Woodruff Family/diagnostics.log (every device's), so a problem on any device can be looked into
/// without anyone sending a report.
@MainActor
final class Diagnostics: NSObject {
    static let shared = Diagnostics()

    /// The synced settings item: device id → that device's latest summaries (newest first, a few).
    static let key = "diagnostics"
    private static let keptPerDevice = 12
    /// The camera alerts' lines are kept apart, as many again: a busy camera's alerts don't push a crash out.
    private static let alertsKept = 12
    /// So are the problems Apple reports (crashes, freezes, CPU, disk writes, slow launches), as many again: the lines on
    /// how films played, timings and stutters (one with every film any TV starts) pushed them out within a day or two.
    private static let problemsKept = 12
    /// The lines that aren't problems (Settings' "Crashes and Freezes" counts the rest: `SpeedRows`).
    private static let notes: Set<String> = ["Stall", "Timing", "Playback", "Alert"]

    struct Report: Codable, Equatable {
        var at: Double
        var kind: String        // "Crash", "Freeze", "Slow Launch", "CPU", "Disk Writes"
        var build: String
        var detail: String
    }

    private var started = false

    func start() {
        guard !started, !Demo.isOn else { return }
        started = true
        // How long each film takes to start on a TV's own player, as the TVs' answers show it: a slow start is in
        // the family's log from then on, with which part of it was slow.
        Fleet.shared.onFilmStart = { tv, start in
            let length = start.lengthKnown.map { String(format: "its length was known after %.0f s", $0) } ?? "its length was never said"
            Diagnostics.shared.notePlayback(String(format: "%@: %@ began playing %.0f s after its player opened; %@ (asked every %.0f s)",
                                                   tv, start.title, start.seconds, length, start.within))
        }
        // A film the app was ended in the middle of last time (the Apple TV reports that nowhere else).
        PlayCrumb.reportLast()
        #if os(iOS)
        // What this iPhone's Apple Home lists, as Apple Home describes it (`DeviceLog`): the Macs can't see an
        // iPhone's own, so it travels to their log with the rest.
        DeviceLog.relay = { source, lines in Diagnostics.shared.noteDevices(source, lines) }
        #endif
        #if !os(tvOS)
        MXMetricManager.shared.add(self)
        // What was delivered while the app wasn't running: fetched and read off the main thread.
        Task.detached(priority: .utility) { self.take(MXMetricManager.shared.pastDiagnosticPayloads) }
        #endif
        #if os(iOS)
        // The camera alerts the notification extension showed while the app wasn't running.
        takeExtensionAlerts()
        #endif
        #if os(macOS)
        writeFamilyLog()
        #endif
    }

    /// This device's reports in the last [days] days.
    func recent(days: Double = 7) -> [Report] {
        let since = Date().timeIntervalSince1970 - days * 86_400
        return mine().filter { $0.at >= since }
    }

    // MARK: Taking reports in

    #if !os(tvOS)
    /// Apple's reports, read into a line each and kept. Read off the main thread: each one is its whole call stacks
    /// as JSON, and every past report is handed over again as the app opens (it held up the first moments of
    /// every launch).
    nonisolated fileprivate func take(_ payloads: [MXDiagnosticPayload]) {
        guard !payloads.isEmpty else { return }
        Task.detached(priority: .utility) {
            let new = self.lines(payloads)
            await self.add(new)
        }
    }

    nonisolated private func lines(_ payloads: [MXDiagnosticPayload]) -> [Report] {
        var new: [Report] = []
        for p in payloads {
            saveFull(p)
            // Stamped with the time Apple's report covers up to, the same each time it's handed over: stamped with
            // now, every launch kept every past report again as a new one (and sent the lot to the family again).
            let at = p.timeStampEnd.timeIntervalSince1970
            for c in p.crashDiagnostics ?? [] { new.append(report(c, "Crash", crashDetail(c), at)) }
            for h in p.hangDiagnostics ?? [] {
                new.append(report(h, "Freeze", "\(seconds(h.hangDuration)) without responding" + frames(h.callStackTree), at))
            }
            for c in p.cpuExceptionDiagnostics ?? [] { new.append(report(c, "CPU", "\(seconds(c.totalCPUTime)) of CPU" + frames(c.callStackTree), at)) }
            for d in p.diskWriteExceptionDiagnostics ?? [] { new.append(report(d, "Disk Writes", "\(d.totalWritesCaused)" + frames(d.callStackTree), at)) }
            #if os(iOS) || os(tvOS)
            // Slow launches: reported on the iPhone only (Apple has none for the Mac).
            for l in p.appLaunchDiagnostics ?? [] { new.append(report(l, "Slow Launch", "\(seconds(l.launchDuration)) to open" + frames(l.callStackTree), at)) }
            #endif
        }
        return new
    }
    #endif

    /// The app's own stall detector: a moment the screen froze (`StallMonitor`), as a report like Apple's.
    func noteStall(seconds: Double, screen: String) {
        add([Report(at: Date().timeIntervalSince1970, kind: "Stall", build: AppBuild.label,
                    detail: String(format: "%.1f s frozen on %@", seconds, screen))])
    }

    /// How a film played here (or why it didn't), for the Macs' log.
    func notePlayback(_ detail: String) {
        #if os(iOS) || os(tvOS)
        // The film check prints its lines; they aren't kept, and never reach the family's log.
        if PhoneFilmCheck.on {
            PhoneFilmCheck.say("PLAYBACK " + detail)
            return
        }
        #endif
        #if os(macOS)
        if MacFilmCheck.on {
            MacFilmCheck.say("PLAYBACK " + detail)
            return
        }
        #endif
        // (Not from a picture run's sample data: its lines went into the family's log under a made-up device.)
        guard !Demo.isOn else { return }
        add([Report(at: Date().timeIntervalSince1970, kind: "Playback", build: AppBuild.label, detail: detail)])
    }

    /// A source's devices as it describes them (`DeviceLog`), in pieces of a line each (at most ten).
    func noteDevices(_ source: String, _ lines: [String]) {
        guard !Demo.isOn else { return }
        var pieces: [String] = []
        var piece = ""
        for line in lines {
            if !piece.isEmpty, piece.count + line.count > 800 {
                pieces.append(piece)
                piece = ""
            }
            if !piece.isEmpty { piece += " ;; " }
            piece += String(line.prefix(800))
        }
        if !piece.isEmpty { pieces.append(piece) }
        let now = Date().timeIntervalSince1970
        let count = min(pieces.count, 10)
        add(pieces.prefix(count).enumerated().map { i, text in
            Report(at: now + Double(i) / 100, kind: "Timing", build: AppBuild.label, detail: "Devices, \(source) \(i + 1)/\(count): \(text)")
        })
    }

    /// A timing worth reading from the Macs (the first camera each launch, step by step).
    func noteTiming(_ detail: String) {
        add([Report(at: Date().timeIntervalSince1970, kind: "Timing", build: AppBuild.label, detail: detail)])
    }

    /// A camera alert shown on this device (`CameraEventMedia.alertLine`): the Macs' log had nothing on alerts.
    func noteAlert(_ line: String, at: Date = Date()) {
        guard !Demo.isOn else { return }
        add([Report(at: at.timeIntervalSince1970, kind: "Alert", build: AppBuild.label, detail: line)])
    }

    #if os(iOS)
    /// The camera alerts the notification extension showed since the app last ran (it notes them for the app).
    func takeExtensionAlerts() {
        guard !Demo.isOn else { return }
        let lines = CameraEventMedia.takeAlertLines()
        guard !lines.isEmpty else { return }
        add(lines.map { Report(at: $0.at.timeIntervalSince1970, kind: "Alert", build: AppBuild.label, detail: $0.line) })
    }
    #endif

    private func add(_ new: [Report]) {
        guard !new.isEmpty else { return }
        #if os(tvOS)
        // An Apple TV's settings don't reach the Macs from where it is: each line goes straight to the Mac Studio too.
        for r in new { TVDiagnosticsRelay.send(kind: r.kind, detail: r.detail, build: r.build) }
        #endif
        var list = mine()
        let before = list
        for r in new where !list.contains(r) { list.append(r) }
        list.sort { $0.at > $1.at }
        let problems = list.filter { !Self.notes.contains($0.kind) }.prefix(Self.problemsKept)
        let alerts = list.filter { $0.kind == "Alert" }.prefix(Self.alertsKept)
        let rest = list.filter { Self.notes.contains($0.kind) && $0.kind != "Alert" }.prefix(Self.keptPerDevice)
        list = (Array(problems) + Array(rest) + Array(alerts)).sorted { $0.at > $1.at }
        // Nothing new (Apple's past reports, kept already): nothing is saved or sent on again.
        guard list != before else { return }
        var family = Saved.load(Self.key, as: [String: String].self) ?? [:]
        if let data = try? JSONEncoder().encode(list), let text = String(data: data, encoding: .utf8) {
            family[deviceKey] = text
            Saved.save(Self.key, family)   // the settings sync notices and passes it on
        }
        #if os(macOS)
        writeFamilyLog()
        #endif
    }

    #if !os(tvOS)
    nonisolated private func report(_ d: MXDiagnostic, _ kind: String, _ detail: String, _ at: Double) -> Report {
        Report(at: at, kind: kind, build: d.metaData.applicationBuildVersion, detail: detail)
    }
    #endif

    #if !os(tvOS)
    nonisolated private func crashDetail(_ c: MXCrashDiagnostic) -> String {
        var bits: [String] = []
        if let t = c.exceptionType { bits.append("exception \(t)") }
        if let s = c.signal { bits.append("signal \(s)") }
        if let r = c.terminationReason, !r.isEmpty { bits.append(r) }
        if let o = c.virtualMemoryRegionInfo, !o.isEmpty { bits.append(String(o.prefix(120))) }
        return (bits.isEmpty ? "crashed" : bits.joined(separator: ", ")) + frames(c.callStackTree)
    }
    #endif

    nonisolated private func seconds(_ m: Measurement<UnitDuration>) -> String {
        String(format: "%.1f s", m.converted(to: .seconds).value)
    }

    #if !os(tvOS)
    /// The first frames of the thread that was running (binary and offset; symbols are matched to the build later).
    nonisolated private func frames(_ tree: MXCallStackTree) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: tree.jsonRepresentation()) as? [String: Any],
              let stacks = json["callStacks"] as? [[String: Any]] else { return "" }
        let stack = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks.first
        var out: [String] = []
        var frame = (stack?["callStackRootFrames"] as? [[String: Any]])?.first
        while let f = frame, out.count < 8 {
            let name = f["binaryName"] as? String ?? "?"
            let offset = f["offsetIntoBinaryTextSegment"] as? Int ?? 0
            out.append("\(name)+\(offset)")
            frame = (f["subFrames"] as? [[String: Any]])?.first
        }
        return out.isEmpty ? "" : " | " + out.joined(separator: " < ")
    }
    #endif

    // MARK: Where they're kept

    /// This device, as the family's settings know it.
    private var deviceKey: String {
        let p = Fleet.shared.phone
        return "\(p.name) (\(p.id.prefix(8)))"
    }

    private func mine() -> [Report] {
        let family = Saved.load(Self.key, as: [String: String].self) ?? [:]
        guard let text = family[deviceKey], let data = text.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([Report].self, from: data)) ?? []
    }

    nonisolated private static var folder: URL? {
        #if os(macOS)
        guard let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return nil }
        let dir = lib.appendingPathComponent("Logs/Woodruff Family/Diagnostics", isDirectory: true)
        #else
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("Diagnostics", isDirectory: true)
        #endif
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    #if !os(tvOS)
    /// The whole report as Apple gave it (the last 20 kept).
    nonisolated private func saveFull(_ p: MXDiagnosticPayload) {
        guard let dir = Self.folder else { return }
        let data = p.jsonRepresentation()
        let name = "\(Int(p.timeStampEnd.timeIntervalSince1970)).json"
        DispatchQueue.global(qos: .utility).async {
            try? data.write(to: dir.appendingPathComponent(name), options: .atomic)
            let fm = FileManager.default
            let all = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
            for old in all.dropFirst(20) { try? fm.removeItem(at: old) }
        }
    }
    #endif

    #if os(macOS)
    /// Every device's summaries, newest first, in ~/Library/Logs/Woodruff Family/diagnostics.log.
    /// A line of an Apple TV's own diagnostics, sent straight to this Mac (GET /diag on the camera share), kept in
    /// ~/Library/Logs/Woodruff Family/appletv.log.
    func noteRemote(device: String, build: String, kind: String, detail: String) {
        func clean(_ s: String) -> String {
            String(s.prefix(600)).replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        }
        let line = "\(ISO8601DateFormatter.plain.string(from: Date()))\t\(clean(device))\tbuild \(clean(build))\t\(clean(kind))\t\(clean(detail))\n"
        guard let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        let file = lib.appendingPathComponent("Logs/Woodruff Family/appletv.log")
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = Data(line.utf8)
            if let h = try? FileHandle(forWritingTo: file) {
                defer { try? h.close() }
                // Kept short: started again once it's past a megabyte.
                if let size = try? h.seekToEnd(), size > 1 << 20 { try? h.truncate(atOffset: 0) }
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: file)
            }
        }
    }

    func writeFamilyLog() {
        let family = Saved.load(Self.key, as: [String: String].self) ?? [:]
        var lines: [(Double, String)] = []
        let f = ISO8601DateFormatter.plain
        for (device, text) in family {
            guard let data = text.data(using: .utf8), let list = try? JSONDecoder().decode([Report].self, from: data) else { continue }
            for r in list {
                lines.append((r.at, "\(f.string(from: Date(timeIntervalSince1970: r.at)))\t\(device)\tbuild \(r.build)\t\(r.kind)\t\(r.detail)"))
            }
        }
        let text = lines.sorted { $0.0 > $1.0 }.map(\.1).joined(separator: "\n") + "\n"
        guard let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        let file = lib.appendingPathComponent("Logs/Woodruff Family/diagnostics.log")
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.data(using: .utf8)?.write(to: file, options: .atomic)
        }
    }
    #endif
}

#if !os(tvOS)
extension Diagnostics: MXMetricManagerSubscriber {
    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        Task { @MainActor in Diagnostics.shared.take(payloads) }
    }
}
#endif
