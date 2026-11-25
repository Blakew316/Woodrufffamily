import AppKit
import AVFoundation

/// A film played by the Mac app itself in its film window with nobody at the Mac, to see how its two players get on
/// with it, as `PhoneFilmCheck` does in the iPhone simulator. Run as a second copy of the app beside the family's
/// own, as a picture run is (`MacSnapshot`):
///
///     open -n -a "Woodruff Family" --args -demo YES -macFilmCheck http://127.0.0.1:8777/film.mp4 \
///         -macFilmCheckOut /a/folder -macFilmCheckStart 2157 -macFilmCheckPlayer own -macFilmCheckSeconds 90 \
///         -macFilmCheckScript "20:pause;25:play;30:shot"
///
/// - The film comes from that address in place of Google Drive: any server that answers Range requests with the
///   whole file's size in Content-Range, as Google does.
/// - `-macFilmCheckOut`: the folder its lines (check.log) and pictures of the film's window (shot-30.png) go in.
/// - `-macFilmCheckStart`: where the film was left off (seconds). `-macFilmCheckPlayer`: "apple" (Apple's player,
///   which hands the film to the app's own when it must) or "own".
/// - `-macFilmCheckScript`: things done at those seconds, as someone at the Mac would: seek, pause, play, close,
///   shot (a picture of the window); for the app's own player controls, speed, back, forward, playpause, space,
///   words, menu; for Apple's player handover (to the app's own player, now) and stick (held still from then on).
///
/// Every "Playback" line the players write for the Macs' log is written to check.log ("PLAYBACK …") instead of
/// kept, and every five seconds a line says where the film is and how the player and its stream stand ("CHECK …").
/// Nothing of the film is kept for Continue Watching, its pieces go in a folder of their own, and the copy quits
/// when it's done. Only this launch's own arguments are read, never a saved setting.
@MainActor
enum MacFilmCheck {
    /// The film check is on for this launch.
    nonisolated(unsafe) private(set) static var on = false
    private static var asked = false
    private static var folder: URL?
    private static var log: FileHandle?

    static func say(_ words: String) {
        guard let data = (words + "\n").data(using: .utf8) else { return }
        log?.write(data)
    }

    static func startIfAsked() {
        let given = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        guard !asked, let address = given["macFilmCheck"] as? String, let url = URL(string: address),
              url.scheme == "http" || url.scheme == "https",
              let dir = given["macFilmCheckOut"] as? String, !dir.isEmpty else { return }
        asked = true
        on = true
        GoogleDrive.checkURL = url
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("check.log")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        log = try? FileHandle(forWritingTo: file)
        self.folder = folder
        func number(_ key: String) -> Double? {
            (given[key] as? String).flatMap { Double($0) } ?? (given[key] as? NSNumber)?.doubleValue
        }
        let start = max(0, number("macFilmCheckStart") ?? 0)
        let seconds = max(10, number("macFilmCheckSeconds") ?? 120)
        let own = (given["macFilmCheckPlayer"] as? String) == "own"
        let steps = script(given["macFilmCheckScript"] as? String ?? "")
        Task { @MainActor in
            // The app's own start comes first.
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            let play = PhonePlay(source: .drive("filmcheck"), key: "drive:filmcheck", title: "Film check", start: start)
            // (A run before this one may have left it remembered as a film for the app's own player.)
            MacOwnPlayer.forget(play.key)
            FilmIndex.forget("filmcheck")
            say("CHECK starting in \(own ? "the app’s own player" : "Apple’s player") from \(Int(start)) s in, for \(Int(seconds)) s")
            if own {
                MacOwnPlayer.shared.present(play)
            } else {
                MacOwnPlayer.start(play)
            }
            let began = Date()
            var done = 0
            var lines = 0
            while true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let at = Date().timeIntervalSince(began)
                while done < steps.count, steps[done].at <= at {
                    let step = steps[done]
                    done += 1
                    say("CHECK \(Int(at)) s: doing \(step.what)" + (step.value.map { " \($0)" } ?? ""))
                    if step.what == "shot" {
                        shoot("shot-\(Int(step.at))")
                    } else if !MacOwnPlayer.shared.checkDo(step.what, step.value) {
                        MacPlayer.shared.checkDo(step.what, step.value)
                    }
                }
                if Int(at) / 5 != lines {
                    lines = Int(at) / 5
                    say("CHECK \(Int(at)) s: " + (MacOwnPlayer.shared.checkLine ?? MacPlayer.shared.checkLine ?? "no film is open"))
                }
                if at >= seconds { break }
            }
            MacOwnPlayer.forget(play.key)
            FilmIndex.forget("filmcheck")
            say("CHECK finished")
            try? log?.synchronize()
            // Gone at once, without the app's own goodbyes (which write what it holds of the family's library: this
            // copy's is from when it started).
            exit(0)
        }
    }

    /// A picture of the film's window, written as [name].png, and a line saying how it was made.
    private static func shoot(_ name: String) {
        guard let folder, let window = MacOwnPlayer.shared.checkWindow ?? MacPlayer.shared.checkWindow else {
            say("CHECK   \(name): no film window")
            return
        }
        guard let made = MacSnapshot.picture(of: window) else {
            say("CHECK   \(name): nothing to draw")
            return
        }
        let rep = NSBitmapImageRep(cgImage: made.picture)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: folder.appendingPathComponent("\(name).png"))
        say("CHECK   \(name): \(made.picture.width)×\(made.picture.height) pixels, \(made.how)")
    }

    /// "30:seek=1200;60:pause" as steps, in the order they come.
    private static func script(_ text: String) -> [(at: Double, what: String, value: Double?)] {
        var steps: [(at: Double, what: String, value: Double?)] = []
        for part in text.split(separator: ";") {
            let halves = part.split(separator: ":", maxSplits: 1)
            guard halves.count == 2, let at = Double(halves[0].trimmingCharacters(in: .whitespaces)) else { continue }
            let act = halves[1].split(separator: "=", maxSplits: 1)
            guard let what = act.first else { continue }
            steps.append((at: at, what: what.trimmingCharacters(in: .whitespaces), value: act.count > 1 ? Double(act[1]) : nil))
        }
        return steps.sorted { $0.at < $1.at }
    }
}
