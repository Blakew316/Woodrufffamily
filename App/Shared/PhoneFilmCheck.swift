#if os(iOS) || os(tvOS)
import UIKit
import AVFoundation

/// A film played by the app itself on an iPhone, iPad or Apple TV, to see how its players get on with a film without
/// anyone watching, as `FilmCheck` does on the Mac. Run in the simulator, on a Mac (the Apple TV app's the same way,
/// under its own name, com.blakew316.woodruff.tv):
///
///     xcrun simctl launch --console <device> com.blakew316.woodruff -demo YES \
///         -phoneFilmCheck http://127.0.0.1:8777/film.mp4 -phoneFilmCheckStart 2157 \
///         -phoneFilmCheckPlayer apple -phoneFilmCheckSeconds 420
///
/// - The film comes from that address in place of Google Drive: any server that answers Range requests with the
///   whole file's size in Content-Range, as Google does.
/// - `-phoneFilmCheckStart`: where the film was left off (seconds), as Continue Watching would start it.
/// - `-phoneFilmCheckPlayer`: "apple" (Apple's player, which hands the film to the app's own when it must) or "own".
/// - `-phoneFilmCheckMute YES`: without its sound (for a run on a real device: `xcrun devicectl device process launch
///   --console --device <its name> com.blakew316.woodruff -demo YES -phoneFilmCheck http://<this Mac>:8777/film.mp4 …`).
/// - `-phoneFilmCheckScript "30:seek=1200;60:pause;65:play;90:speed=2"`: things done at those seconds, as someone
///   watching would: seek, pause, play, and for the app's own player's screen controls, hide, speed, fill, pip, back,
///   forward, playpause, words, close. For Apple's player also handover (to the app's own player, now) and stick
///   (held still from then on, as a player that has stopped by itself stands, to see what is done about it).
///
/// Every "Playback" line the players write for the Macs' log is printed ("PLAYBACK …") instead of kept, and every
/// five seconds a line says where the film is and how the player and its stream stand ("CHECK …").
///
/// Only this launch's own arguments are read, never a saved setting: nothing on one of the family's devices turns it on.
@MainActor
enum PhoneFilmCheck {
    /// The film check is on for this launch; its film plays without its sound.
    nonisolated(unsafe) private(set) static var on = false
    nonisolated(unsafe) private(set) static var mute = false
    private static var asked = false

    static func say(_ words: String) {
        print(words)
        fflush(stdout)
    }

    static func startIfAsked() {
        let given = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        guard !asked, let address = given["phoneFilmCheck"] as? String, let url = URL(string: address),
              url.scheme == "http" || url.scheme == "https" else { return }
        asked = true
        on = true
        mute = (given["phoneFilmCheckMute"] as? String).map { ["yes", "true", "1"].contains($0.lowercased()) }
            ?? (given["phoneFilmCheckMute"] as? NSNumber)?.boolValue ?? false
        GoogleDrive.checkURL = url
        func number(_ key: String) -> Double? {
            (given[key] as? String).flatMap { Double($0) } ?? (given[key] as? NSNumber)?.doubleValue
        }
        let start = max(0, number("phoneFilmCheckStart") ?? 0)
        let seconds = max(10, number("phoneFilmCheckSeconds") ?? 300)
        let own = (given["phoneFilmCheckPlayer"] as? String) == "own"
        let steps = script(given["phoneFilmCheckScript"] as? String ?? "")
        Task { @MainActor in
            // The app's own start comes first.
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            let play = PhonePlay(source: .drive("filmcheck"), key: "drive:filmcheck", title: "Film check", start: start)
            say("CHECK starting in \(own ? "the app’s own player" : "Apple’s player") from \(Int(start)) s in, for \(Int(seconds)) s")
            #if os(iOS)
            // (A run before this one may have left it remembered as a film for the app's own player.)
            PhoneOwnPlayer.forget(play.key)
            if own {
                NativePlayer.shared.closeForAnother()
                PhoneOwnPlayer.shared.present(play)
            } else {
                PhoneOwnPlayer.start(play)
            }
            #else
            // (The Apple TV's own player has every film unless Settings says otherwise: Apple's is asked for by name.)
            if own {
                NativePlayer.shared.closeForAnother()
                OwnPlayer.shared.present(play)
            } else {
                OwnPlayer.shared.closeForAnother()
                NativePlayer.shared.present(play)
            }
            #endif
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
                    #if os(iOS)
                    if !PhoneOwnPlayer.shared.checkDo(step.what, step.value) { NativePlayer.shared.checkDo(step.what, step.value) }
                    #else
                    if !OwnPlayer.shared.checkDo(step.what, step.value) { NativePlayer.shared.checkDo(step.what, step.value) }
                    #endif
                }
                if Int(at) / 5 != lines {
                    lines = Int(at) / 5
                    let state = UIApplication.shared.applicationState == .active ? "" : " (the app isn’t in front)"
                    #if os(iOS)
                    let line = PhoneOwnPlayer.shared.checkLine ?? NativePlayer.shared.checkLine
                    #else
                    let line = OwnPlayer.shared.checkLine ?? NativePlayer.shared.checkLine
                    #endif
                    // (With the note the Mac Studio's updater reads to leave a film alone: `PlayCrumb`.)
                    say("CHECK \(Int(at)) s\(state): " + (line ?? "no film is open") + "; " + PlayCrumb.checkWords)
                }
                if at >= seconds { break }
            }
            say("CHECK finished")
        }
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
#endif
