import SwiftUI
import AVKit
import os
import WoodruffKit

/// A film or episode from the TV's library played on this iPhone, iPad or Mac instead of a TV: the TV that holds
/// the library streams it (from its own storage, or from Drive with its sign-in), and Apple's player shows it, from
/// where it was left off.
struct PhonePlay: Identifiable {
    let id = UUID()
    /// Where it comes from: the TV's stream, or Google Drive itself (signed in here).
    enum Source { case url(URL), drive(String) }
    var source: Source
    var key: String
    var title: String
    var start: Double   // seconds
    /// The title's picture, shown while it starts.
    var art: URL? = nil
    /// Playing the app's own copy of the film's file in Drive: the file it's a copy of.
    var copyOf: String? = nil

    /// The same film, from [copy] of its file [original].
    func playing(copy: String, of original: String) -> PhonePlay {
        PhonePlay(source: .drive(copy), key: key, title: title, start: start, art: art, copyOf: original)
    }
}

@Observable @MainActor
final class PhonePlayback {
    static let shared = PhonePlayback()

    /// Settings → Watch: the Play button plays on this device instead of the TV.
    static var playsHere: Bool { UserDefaults.standard.string(forKey: "watch.playOn") == "here" }

    /// "iPhone", "iPad", "Apple TV" or "This Mac", for the button (and the progress the TVs read).
    static var deviceName: String {
        #if os(tvOS)
        return "Apple TV"
        #elseif os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        return "This Mac"
        #endif
    }

    /// Formats Apple's player can't open; the TV plays those (and Downloads doesn't offer them: `DriveDownloads.playable`).
    static let unplayable: Set<String> = ["mkv", "avi", "wmv", "flv", "webm", "ts", "m2ts", "vob", "divx", "rmvb", "ogv"]

    /// How close to where it was left off it starts: the nearest keyframe within two seconds, which needs no extra
    /// fetching or decoding (an exact frame can take seconds longer over a stream).
    nonisolated static let nearEnough = CMTime(seconds: 2, preferredTimescale: 600)

    /// The player buffers as it judges best from the start: enough before the first frame that a big film (a 4K
    /// remux) doesn't stutter as it starts, which a two-second start buffer made it do.
    nonisolated static func quickStart(_ item: AVPlayerItem) {
        item.preferredForwardBufferDuration = 0
    }

    /// Once it's playing: about a minute ahead at most, as the Android TVs' player keeps. Left to itself the player read
    /// big films minutes ahead of what was watched, and Google Drive limits how much of one file it sends in a day: a
    /// few starts and stops of the same film used that up, and Google refused it for the rest of the day.
    nonisolated static func playing(_ item: AVPlayerItem) {
        item.preferredForwardBufferDuration = 60
    }

    /// The resume point, asked for before the player has read the file, so the first parts it fetches are from
    /// there and not from the start.
    nonisolated static func seekAhead(_ p: AVPlayer, _ play: PhonePlay) {
        guard play.start > 5 else { return }
        p.seek(to: CMTime(seconds: play.start, preferredTimescale: 600), toleranceBefore: nearEnough, toleranceAfter: nearEnough)
    }

    /// Once the file is open: at the resume point (again, if the early ask didn't take) and playing.
    static func begin(_ p: AVPlayer, _ play: PhonePlay) async {
        await toResumePoint(p, play)
        startPlaying(p)
    }

    /// At the resume point once the file is open, if the early ask didn't take.
    static func toResumePoint(_ p: AVPlayer, _ play: PhonePlay) async {
        guard play.start > 5, abs(p.currentTime().seconds - play.start) > 3 else { return }
        // A seek that reports back is refused (an exception) until the item is open, and another may have just
        // taken over: then it's asked for the way that waits for it.
        guard p.currentItem?.status == .readyToPlay else { seekAhead(p, play); return }
        _ = await p.seek(to: CMTime(seconds: play.start, preferredTimescale: 600), toleranceBefore: nearEnough, toleranceAfter: nearEnough)
    }

    /// The sound track and the subtitles picked on [old], picked on [next]: the very track where [next] has it in the
    /// same place (the same file opened again), else the first one Apple's player can play with the same language and
    /// name. Subtitles turned off stay off. A track it can't play is never picked: two sound tracks in one language
    /// both go by the language's name, and the first is often the film's TrueHD or DTS one, so a film picked onto
    /// the one after it came back from a reopen on the first, in silence.
    nonisolated static func carryChoices(from old: AVPlayerItem, to next: AVPlayerItem) async {
        for kind in [AVMediaCharacteristic.audible, AVMediaCharacteristic.legible] {
            guard let before = try? await old.asset.loadMediaSelectionGroup(for: kind),
                  let after = try? await next.asset.loadMediaSelectionGroup(for: kind) else { continue }
            guard let had = old.currentMediaSelection.selectedMediaOption(in: before) else {
                if kind == .legible, after.allowsEmptySelection { next.select(nil, in: after) }
                continue
            }
            func alike(_ o: AVMediaSelectionOption) -> Bool {
                o.mediaType == had.mediaType && o.extendedLanguageTag == had.extendedLanguageTag && o.displayName == had.displayName
            }
            var same: AVMediaSelectionOption?
            if let i = before.options.firstIndex(of: had), i < after.options.count, alike(after.options[i]) {
                same = after.options[i]
            } else {
                same = after.options.first { $0.isPlayable && alike($0) }
            }
            if let same, same.isPlayable { next.select(same, in: after) }
        }
    }

    /// What someone has chosen in Apple's player for a film, for a player that takes the film over part-way: the
    /// language of its sound, its subtitles' (or that they're off), and how fast it plays.
    struct Choices {
        var sound: String?
        var words: String?
        var wordsOff = false
        var speed = 1.0
        /// The very tracks, when the choice was made in the app's own player: a film opened again there comes back
        /// on them, not on the first track in the same language (a film and its commentary, two mixes in one
        /// language, tracks the file gives no language for).
        var soundTrack: FilmPlayer.Sound? = nil
        var wordsTrack: FilmPlayer.Words? = nil
    }

    /// What's chosen in the app's own player now ([player], playing at [speed] times).
    static func choices(of player: FilmPlayer, speed: Double) -> Choices {
        let film = player.film
        let sound = film.sounds.first { $0.id == film.sound }
        let words = film.words.first { $0.id == film.showing }
        return Choices(sound: sound?.language, words: words.map { $0.language ?? "und" }, wordsOff: words == nil, speed: speed,
                       soundTrack: sound, wordsTrack: words)
    }

    /// Takes up [chosen] in the app's own player as its film opens: the very track where the film still has it as it
    /// was (the same file opened again), else the first one in its language. The speed is the screen's to take.
    static func take(_ chosen: Choices, in player: FilmPlayer) {
        let film = player.film
        let sound = chosen.soundTrack.flatMap { had in film.sounds.first { $0 == had && $0.playable } }
            ?? film.sounds.first { $0.playable && sameLanguage($0.language, chosen.sound) }
        if let sound, sound.id != film.sound { player.choose(sound: sound.id) }
        if chosen.wordsOff {
            player.choose(words: nil)
        } else if let very = chosen.wordsTrack.flatMap({ had in film.words.first { $0 == had } }) {
            player.choose(words: very.id)
        } else if chosen.words != nil,
                  let same = film.words.first(where: { sameLanguage($0.language, chosen.words) }) ?? film.words.first {
            player.choose(words: same.id)
        }
    }

    /// What was chosen in the app's own player ([chosen]), picked on [item] in Apple's, for a film handed back to it
    /// part-way: its sound and its subtitles in the same language, as far as the item has them. Subtitles turned off
    /// stay off. Apple's own choice of sound is left when it's in that language already, and a track Apple's player
    /// can't play is never picked (the films have DTS and TrueHD tracks beside the ones it plays: the first track in
    /// the language can be one of those, and the film would go on with no sound).
    nonisolated static func apply(_ chosen: Choices, to item: AVPlayerItem) async {
        if let want = chosen.sound, let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
           !sameLanguage(item.currentMediaSelection.selectedMediaOption(in: group)?.extendedLanguageTag, want),
           let same = group.options.first(where: { $0.isPlayable && sameLanguage($0.extendedLanguageTag, want) }) {
            item.select(same, in: group)
        }
        if let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) {
            if chosen.wordsOff {
                if group.allowsEmptySelection { item.select(nil, in: group) }
            } else if let want = chosen.words,
                      !sameLanguage(item.currentMediaSelection.selectedMediaOption(in: group)?.extendedLanguageTag, want),
                      let same = group.options.first(where: { $0.isPlayable && sameLanguage($0.extendedLanguageTag, want) }) {
                item.select(same, in: group)
            }
        }
    }

    /// What's chosen for [item] now. (Asked of the item's own tracks, which are read already for a film that has
    /// played; waited for a second and a half at most all the same: an item that has stopped answering may never
    /// say, and the film it's asked for must go on without it.)
    static func choices(of item: AVPlayerItem?, speed: Double) async -> Choices {
        guard let item else { return Choices(speed: speed) }
        final class Found { var choices: Choices; init(_ c: Choices) { choices = c } }
        let found = Found(Choices(speed: speed))
        let read = Task { @MainActor in
            var c = Choices(speed: speed)
            if let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
               let picked = item.currentMediaSelection.selectedMediaOption(in: group) {
                c.sound = picked.extendedLanguageTag
            }
            if let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) {
                if let picked = item.currentMediaSelection.selectedMediaOption(in: group) {
                    c.words = picked.extendedLanguageTag ?? "und"
                } else {
                    c.wordsOff = true
                }
            }
            found.choices = c
        }
        await wait(for: read, atMost: 1.5)
        return found.choices
    }

    /// Films just started here whose place among the family's devices is being asked for (`catchUp`): where each has
    /// got to isn't kept meanwhile (`holdsPlace`).
    private static var catchingUp: Set<UUID> = []

    /// Whether [play]'s place is being caught up with the family's: nothing is kept of it until that's done.
    static func holdsPlace(_ play: PhonePlay) -> Bool { catchingUp.contains(play.id) }

    /// What a player did with a newer place for the film just started in it (`catchUp`): moved there; not yet (the
    /// film still opening, or not yet at the place it starts from: asked again in a moment); or nothing (another
    /// film, or one someone has already moved along).
    enum CaughtUp { case moved, opening, no }

    /// A film from Drive was started here from the place this device had for it. The family's devices share their
    /// places every few minutes, so another may have moved on since (the film watched on a TV to 1:10 and stopped a
    /// minute ago, this device still at 0:40): it started from the old place, and ten seconds later that was kept as
    /// the family's newest, over the TV's. So the places are shared now, as the film starts; nothing is kept of this
    /// film until that's done (fifteen seconds at most); and if another device had got further, a film still where
    /// it was started moves there. Not one started over on purpose ([fromStart]).
    static func catchUp(_ play: PhonePlay, fromStart: Bool) {
        guard !fromStart, play.key.hasPrefix("drive:"), GoogleDrive.signedIn else { return }
        #if os(macOS)
        guard !MacFilmCheck.on else { return }
        #else
        guard !PhoneFilmCheck.on else { return }
        #endif
        catchingUp.insert(play.id)
        Task { @MainActor in
            defer { catchingUp.remove(play.id) }
            let shared = Task { @MainActor in await DriveLibrary.shared.sync() }
            await wait(for: shared, atMost: 15)
            guard let ms = DriveLibrary.shared.resumePosition(play.key) else { return }
            let latest = ms / 1000
            guard abs(latest - play.start) > 10 else { return }
            // The places can be here before the film has begun (its index still being read, Apple's player still
            // loading or on its way to the place it starts from): asked again until it has, half a minute at most,
            // with nothing kept of it meanwhile.
            for _ in 0..<60 {
                #if os(iOS)
                let own = PhoneOwnPlayer.shared.catchUp(play, to: latest)
                let apple = own == .moved ? CaughtUp.no : NativePlayer.shared.catchUp(play, to: latest)
                #elseif os(tvOS)
                let own = OwnPlayer.shared.catchUp(play, to: latest)
                let apple = own == .moved ? CaughtUp.no : NativePlayer.shared.catchUp(play, to: latest)
                #else
                let own = MacOwnPlayer.shared.catchUp(play, to: latest)
                let apple = own == .moved ? CaughtUp.no : MacPlayer.shared.catchUp(play, to: latest)
                #endif
                if own == .moved || apple == .moved {
                    Diagnostics.shared.notePlayback("\(play.title): started at \(clock(play.start)), but another device had got to \(clock(latest)) since; moved there")
                    return
                }
                guard own == .opening || apple == .opening else { return }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// How a film just started, now at [now], stands to the place it was started from ([play]'s): not there yet
    /// (`.opening`: its first seek still on its way), moved from it (`.no`: one someone has already moved along, or
    /// back, is left where they put it), or still there, give or take what it has played since (nil: it can be
    /// moved). [placed]: its first seek has landed, so a film before its start was put there by someone (skipped
    /// back ten seconds as it started, it was taken for one still on its way and thrown forward a few seconds later).
    /// Not a film whose place was in its first five seconds: that one is started from 0:00, not from its place, and
    /// is before it by the player's own doing for a moment.
    static func awayFromStart(_ play: PhonePlay, now: Double, placed: Bool) -> CaughtUp? {
        guard now.isFinite else { return .opening }
        guard now >= play.start - 3 else { return placed && play.start > 5 ? .no : .opening }
        return now <= play.start + 25 ? nil : .no
    }

    #if os(iOS) || os(tvOS)
    /// The app is put away with a film open (the film stays open under the app, which the system then suspends):
    /// where the family's films have got to is written and shared with the other devices now, held open by the
    /// system for as long as that takes. (Nothing was shared at that moment, and a TV went on with the film from up
    /// to ten minutes back.) Whoever plays the film keeps its place first.
    static func shareAsPutAway() {
        DriveLibrary.shared.flush()
        let app = UIApplication.shared
        var held = UIBackgroundTaskIdentifier.invalid
        let done = {
            if held != .invalid {
                app.endBackgroundTask(held)
                held = .invalid
            }
        }
        held = app.beginBackgroundTask(withName: "Sharing where the film got to") { done() }
        Task { @MainActor in
            await DriveLibrary.shared.sync()
            done()
        }
    }
    #endif

    /// Waits for [task], [seconds] at most: it goes on by itself after that, and whoever asked goes on without it.
    /// (For what's asked of Apple's player and may never be answered: a seek on an item that has stopped, the tracks
    /// of one that never opened. Waited for without a limit, each could park whoever was watching the film.)
    static func wait(for task: Task<Void, Never>, atMost seconds: Double) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var told = false
            Task { @MainActor in
                await task.value
                if !told { told = true; done.resume() }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if !told { told = true; done.resume() }
            }
        }
    }

    /// Whether two language codes, as a film's tracks carry them ("eng", "en", "en-US"), are the same language.
    nonisolated static func sameLanguage(_ a: String?, _ b: String?) -> Bool {
        // ("fre" and "fr" are the same: `FilmLanguage`.)
        FilmLanguage.same(a, b)
    }

    /// Plays, letting the player wait until it can keep up (playImmediately started big films with almost nothing
    /// buffered, so they stuttered for the first seconds).
    static func startPlaying(_ p: AVPlayer) {
        p.automaticallyWaitsToMinimizeStalling = true
        p.play()
    }

    /// How many times a film's stopping to wait is written in the Macs' log, at most.
    static let stallsNoted = 8

    /// The film stopped to wait for more of itself (`AVPlayerItem` playback stalled): written in the Macs' log with
    /// where it was and what the stream was waiting for, so a film that keeps stopping says why. [count]: the times it
    /// has stopped so far.
    static func noteStall(_ title: String, at seconds: Double, count: Int, stream: DriveStream?) {
        guard count <= stallsNoted else { return }
        let head = "\(title): stopped to wait at \(clock(seconds)) (time \(count))"
        guard let stream else {
            Diagnostics.shared.notePlayback(head + ", from a download or the TV")
            return
        }
        stream.waiting { words in Diagnostics.shared.notePlayback(head + ": " + words) }
    }

    /// "41:22": where a film is, for the Macs' log.
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1e15 else { return "?" }
        return String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }

    /// Why the system paused a film (`AVPlayer.rateDidChangeNotification`'s reason), in words; nil for a pause pressed
    /// by someone, or the film's end.
    static func systemPause(_ reason: AVPlayer.RateDidChangeReason?) -> String? {
        guard let reason else { return nil }
        if reason == AVPlayer.RateDidChangeReason.audioSessionInterrupted { return "its sound was taken (a call, Siri, an alarm or another app’s sound)" }
        if reason == AVPlayer.RateDidChangeReason.appBackgrounded { return "the app was put away" }
        if reason == AVPlayer.RateDidChangeReason.setRateFailed { return "the player couldn’t go on" }
        return nil
    }

    /// The reason a rate change notification carries, if it says.
    nonisolated static func reason(_ note: Notification) -> AVPlayer.RateDidChangeReason? {
        (note.userInfo?[AVPlayer.rateDidChangeReasonKey] as? String).map { AVPlayer.RateDidChangeReason(rawValue: $0) }
    }

    /// How long it may take to start before it says so.
    static let startLimit = 30

    static let tooSlow = "It didn’t start within 30 seconds. Check the connection, then try again."

    /// Said when a film froze part-way and opening it again didn’t get it going (`FilmFreeze`).
    static let frozen = "It stopped and couldn’t be started again. Check the connection, then try again."

    /// What a Drive film needs each second (its size over its length) and the fastest it has arrived here, in megabits
    /// a second. Nil until both are known.
    static func rates(_ stream: DriveStream?, _ item: AVPlayerItem?) -> (needs: Double, fastest: Double)? {
        guard let stream, let size = stream.sizeNow(), let length = item?.duration.seconds, length.isFinite, length > 60 else { return nil }
        let fastest = stream.fastestNow()
        guard fastest > 0 else { return nil }
        return (Double(size) * 8 / length / 1_000_000, fastest)
    }

    /// Said instead of "it didn't start" when the connection brings the film slower than it plays.
    static func slowerThanFilm(_ stream: DriveStream?, _ item: AVPlayerItem?) -> String? {
        guard let r = rates(stream, item), r.fastest < r.needs * 0.95 else { return nil }
        return String(format: "This film needs about %.0f megabits a second, and the connection here is giving about %.0f, so it can’t keep up. Move closer to the Wi‑Fi, or play it on a TV.", r.needs, r.fastest)
    }

    /// Gets a Drive video ready to start the moment Play is pressed (a title's page asks when it opens): a token
    /// that will last, and the file's first part.
    static func warm(_ a: PlayAction) {
        guard playsHere, canPlay(a), a.key.hasPrefix("drive:"), GoogleDrive.signedIn,
              DriveDownloads.shared.local(a.key) == nil else { return }
        let id = String(a.key.dropFirst(6))
        #if os(tvOS)
        // The Apple TV's own player opens a film from the index kept here, and reads it from where it was left off:
        // the film's start, fetched ahead, went unused (every page opened, whether or not Play was pressed).
        if FilmIndex.isKept(id) { return }
        #endif
        DriveStream.prefetch(fileID: id)
    }

    /// Something that plays one particular file (not "the next episode", which the TV works out).
    static func canPlay(_ a: PlayAction) -> Bool { a.latest != true }

    /// Every player here keeps where its film has got to now, not as of its last ten-second look: Play pressed on the
    /// film already playing here starts it again from where it is (`PlayRouter.start`), not up to ten seconds back.
    static func keepPlaces() {
        #if os(iOS)
        NativePlayer.shared.keepPlace()
        PhoneOwnPlayer.shared.keepPlace()
        #elseif os(tvOS)
        NativePlayer.shared.keepPlace()
        OwnPlayer.shared.keepPlace()
        #else
        MacPlayer.shared.keepPlace()
        MacOwnPlayer.shared.keepPlace()
        #endif
    }

    /// What to play [a] here, or nil (and it says why) when it can't be.
    static func play(_ a: PlayAction, fleet: Fleet, fromStart: Bool = false) -> PhonePlay? {
        var start = fromStart ? 0 : max(0, (a.position ?? 0) / 1000)
        // Resume from the Drive library: where it was left off as kept now, not as the page last read it (a page
        // still showing, a title's card opening with what it showed last time, a TV's play merged in since). Also when
        // the page's copy says it hasn't been started: Play pressed on a title's page as it opened (with what it showed
        // last time) started an episode left halfway from the beginning, and its place was written over ten seconds
        // later. (Nothing is resumed for a title finished or up next: `resumePosition` is nil for those.)
        // The same with Watch's library from the TV, for a film this device plays itself (from Drive, or downloaded):
        // its place here is kept by the Drive library, not the TV, which hears of it minutes later. Started from the
        // page's place, a film watched here half an hour began again from where the TV last had it, and that old place
        // was kept over the new one ten seconds later.
        // With Watch's library from Drive, the page's place came from the same kept places: when none is kept now (the
        // title finished, marked watched or taken off Continue Watching since, here or on a TV), the page is out of
        // date, and it starts from the beginning. (Started from the page's old place, ten seconds later that was kept
        // again, and the title was back in Continue Watching on every device.) With the TV's library a missing place
        // can just mean this device hasn't heard of it yet: the page's stands.
        if !fromStart, a.key.hasPrefix("drive:"), WatchSources.usesDrive || GoogleDrive.signedIn || DriveDownloads.shared.local(a.key) != nil {
            if let ms = DriveLibrary.shared.resumePosition(a.key) {
                start = ms / 1000
            } else if WatchSources.usesDrive {
                start = 0
            }
        }
        let art = a.key.hasPrefix("drive:") ? DriveLibrary.shared.art(for: a.key) : nil
        // Downloaded here: from the device, with or without a connection.
        if a.key.hasPrefix("drive:"), let file = DriveDownloads.shared.local(a.key) {
            return PhonePlay(source: .url(file), key: a.key, title: a.title, start: start, art: art)
        }
        // A Drive video with Drive signed in here: straight from Google, at home or away.
        if a.key.hasPrefix("drive:"), GoogleDrive.signedIn {
            return PhonePlay(source: .drive(String(a.key.dropFirst(6))), key: a.key, title: a.title, start: start, art: art)
        }
        guard let c = fleet.hubClient() else { fleet.show(TVError.notPaired); return nil }
        let ext = (a.key as NSString).pathExtension.lowercased()
        if unplayable.contains(ext) {
            fleet.alert("Can’t Play on \(deviceName)", "It’s an \(ext.uppercased()) file, which Apple’s player can’t open. Play it on a TV instead.")
            return nil
        }
        return PhonePlay(source: .url(c.streamURL(a.key)), key: a.key, title: a.title, start: start)
    }

    // MARK: What the film is

    /// The film's picture and sound as the player has them, for the Macs' log ("picture hvc1 3840×2160 24 fps Dolby
    /// Vision profile 8; sound ec-3 6 channels; sound dtsh 8 channels, can’t be played here"). A film whose sound
    /// Apple's player can't play shows its picture in silence, and nothing else says why. [also]: more to say after
    /// them (how the Apple TV is set).
    static func noteFormats(of item: AVPlayerItem, title: String, also: String = "") {
        let tracks = item.tracks.compactMap { $0.assetTrack }
        guard !tracks.isEmpty else { return }
        let hdr = AVPlayer.eligibleForHDRPlayback ? "HDR can be shown here" : "HDR can’t be shown here"
        Task { @MainActor in
            var words: [String] = []
            for t in tracks {
                let picture = t.mediaType == .video
                guard picture || t.mediaType == .audio else { continue }
                let formats = (try? await t.load(.formatDescriptions)) ?? []
                let decodable = (try? await t.load(.isDecodable)) ?? true
                var line = picture ? "picture" : "sound"
                if let f = formats.first {
                    line += " " + PhonePlayback.fourLetters(CMFormatDescriptionGetMediaSubType(f))
                    if picture {
                        let size = CMVideoFormatDescriptionGetDimensions(f)
                        line += " \(size.width)×\(size.height)"
                        let rate = (try? await t.load(.nominalFrameRate)) ?? 0
                        if rate > 0 { line += String(format: " %.0f fps", rate) }
                        line += PhonePlayback.dynamicRange(f)
                    } else if let sound = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee {
                        line += " \(sound.mChannelsPerFrame) channels"
                    }
                } else {
                    line += " of a kind the player couldn’t read"
                }
                if !decodable { line += ", can’t be played here" }
                words.append(line)
            }
            guard !words.isEmpty else { return }
            Diagnostics.shared.notePlayback("\(title): " + words.joined(separator: "; ") + "; \(hdr)\(also)")
        }
    }

    /// A format's four-letter name ("hvc1", "ec-3"), or its number when it isn't letters.
    private static func fourLetters(_ code: FourCharCode) -> String {
        var text = ""
        for shift in [24, 16, 8, 0] {
            let byte = UInt8((code >> UInt32(shift)) & 0xFF)
            guard byte >= 0x20, byte < 0x7F else { return String(format: "0x%08X", code) }
            text.append(Character(UnicodeScalar(byte)))
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// " Dolby Vision profile 8", " HDR" or " HLG" when the picture's description says so.
    static func dynamicRange(_ f: CMFormatDescription) -> String {
        if let atoms = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
           let box = (atoms["dvcC"] ?? atoms["dvvC"] ?? atoms["dvwC"]) as? Data {
            return box.count >= 3 ? " Dolby Vision profile \(box[box.startIndex + 2] >> 1)" : " Dolby Vision"
        }
        // (The picture's transfer function, under the name Core Video gives it.)
        let transfer = CMFormatDescriptionGetExtension(f, extensionKey: "CVImageBufferTransferFunction" as CFString) as? String ?? ""
        if transfer.contains("2084") { return " HDR" }
        if transfer.contains("HLG") { return " HLG" }
        return ""
    }

    // MARK: Google's daily limit

    static let limitTitle = "Google Drive’s Daily Limit"
    static let copyOffer = "Google Drive won’t send this film again today. The app can make a copy of it in your Google Drive and play that. The copy needs as much free space as the film, and is removed after two days."
    static let makingCopy = "Making a copy in Google Drive…"

    /// What to say about a film Google refused with its daily limit: that it refuses every film for now (the family's
    /// apps and TVs share one allowance at Google, and it's used up), or only this one. Nothing is offered: a copy of
    /// the film is refused like the film when it's the allowance, and that is what it has been each time it was looked
    /// into. (The copy cases are kept for the players; nothing gives them any more.)
    enum LimitAnswer { case said(String), copy(String), offerCopy(words: String?) }

    static func limitAnswer(for id: String) async -> LimitAnswer {
        // A few other films, asked for a real part of each: any that Google still sends means it's this film alone.
        var sent: String?, refused: [String] = []
        for other in DriveLibrary.shared.otherFiles(than: id) {
            guard let answer = await GoogleDrive.sends(other.id) else { continue }
            if answer { sent = other.title; break }
            refused.append(other.title)
        }
        if let sent {
            Diagnostics.shared.notePlayback("Google still sends \(sent): only this film is refused")
            return .said(GoogleDrive.thisFilmRefused)
        }
        if !refused.isEmpty {
            Diagnostics.shared.notePlayback("Google refuses \(refused.joined(separator: ", ")) too: it is refusing every film for now, not only this one")
            return .said(GoogleDrive.allowanceSpent)
        }
        Diagnostics.shared.notePlayback("Whether Google refuses other films too couldn’t be found out")
        return .said(GoogleDrive.thisFilmRefused)
    }

    /// Everything the player said about a failure, for the diagnostics: each error and the one under it, and its error
    /// log's last line (an HTTP status, say).
    nonisolated static func errorTrail(_ item: AVPlayerItem) -> String {
        var parts: [String] = []
        var e = item.error as NSError?
        for _ in 0..<4 {
            guard let x = e else { break }
            parts.append("\(x.domain) \(x.code)")
            e = x.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        if let ev = item.errorLog()?.events.last {
            parts.append("log \(ev.errorDomain) \(ev.errorStatusCode)" + (ev.errorComment.map { " \($0)" } ?? ""))
        }
        return parts.isEmpty ? "no error" : parts.joined(separator: " < ")
    }

    /// Why [play] stopped, in words someone can act on: Google Drive's own reason when it gave one (a sign-in that
    /// ended, its daily limit), else what's most likely for where it came from.
    nonisolated static func failure(_ error: Error?, _ play: PhonePlay) -> String {
        // (Every way the connection fails, not only the three commonest: a host that can't be reached or found was
        // told as "Apple's player couldn't play it".)
        let offline = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut,
                       NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                       NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff, NSURLErrorSecureConnectionFailed]
        // A Drive request that failed this way reaches here as an OSStatus of the same number (the player keeps only
        // the number): "OSStatus -1001" is a request that timed out. Under URLSession's own error is CFNetwork's of
        // the same number.
        let connection = [NSURLErrorDomain, NSOSStatusErrorDomain, "kCFErrorDomainCFNetwork"]
        func lost(_ x: Error?) -> Bool {
            guard let ns = x as NSError? else { return false }
            return connection.contains(ns.domain) && offline.contains(ns.code)
        }
        var e: Error? = error
        // AVFoundation wraps the reason the stream gave: the innermost one says it best. The connection's failing is
        // looked for at every level as it goes: the innermost under URLSession's error is CFNetwork's, and under the
        // stream's "connection lost" the system's own (a socket's), so a connection that dropped for good was told as
        // "Apple's player couldn't play it", with a TV suggested.
        var noConnection = false
        // (Apple's player losing the system's sound and video services for a moment: not the downloaded copy's doing.)
        var reset = false
        for _ in 0..<4 {
            if let d = e as? GoogleDrive.Failure { return d.message }
            if lost(e) { noConnection = true }
            if let ns = e as NSError?, ns.domain == "AVFoundationErrorDomain", ns.code == -11819 { reset = true }
            guard let inner = (e as NSError?)?.userInfo[NSUnderlyingErrorKey] as? Error else { break }
            e = inner
        }
        if noConnection || lost(e) {
            #if os(tvOS)
            // Apple TV keeps no downloads (Settings → Watch has no Downloads there), and may be on a cable.
            return "No connection. Check the network."
            #else
            return "No connection. Check the Wi‑Fi, or download it in Settings → Watch → Downloads to watch offline."
            #endif
        }
        switch play.source {
        case .drive:
            // What Apple's player said (not a guess at the file's kind: an MP4 can fail too).
            let ns = (e ?? error) as NSError?
            let said = ns?.localizedFailureReason ?? ns?.localizedDescription
            return "Apple’s player couldn’t play it" + (said.map { " (\($0))" } ?? "") + ". Try again, or play it on a TV."
        case .url(let u) where u.isFileURL:
            // A kind of file Apple's player can't open (kept before Downloads stopped offering them): downloading it
            // again would only give the same.
            if DriveDownloads.unplayableCopy(u) {
                return "The downloaded copy is a kind of file Apple’s player can’t open. Remove it in Settings → Watch → Downloads, and play it on a TV instead."
            }
            // (Not the copy: told to remove a good download and fetch it all again.)
            if reset { return "Apple’s player stopped. Close it and play the film again." }
            return "The downloaded copy can’t be played. Remove it in Settings → Watch → Downloads and download it again."
        case .url:
            return error?.localizedDescription ?? "The TV couldn’t send it. Check the TV is on, or play it on a TV instead."
        }
    }
}

/// What's playing, kept while it plays. The system ending the app in the middle of a film (for memory, or for not
/// answering) leaves no report anywhere on an Apple TV: so the next launch says what was playing, how far in and how
/// the memory stood, in the Macs' log.
///
/// The Mac Studio's updater reads this note off each Apple TV and iPhone before it installs a new build there (an
/// install closes the app): one written in the last minute and a half means a film is on screen, and that Apple TV or
/// iPhone is left alone until it isn't (`film_on_screen` in scripts/updater.py). So it stays as it is: written as a
/// film opens, again every ten seconds while the film is on screen, removed as the film closes, under this key, with
/// `at`.
@MainActor
enum PlayCrumb {
    private static let key = "playing.crumb"
    /// The last run's note has been looked for (`reportLast`).
    private static var reported = false

    static func note(_ title: String, _ stage: String, detail: String = "") {
        // The last run's note is looked at before this one takes its place: a film started in the first second after
        // launch (a Continue Watching tile tapped at once) had its fresh note taken for the last run's, reported as
        // ended and removed, and the last run's own was lost.
        if !reported { reportLast() }
        let crumb: [String: Any] = ["title": title, "stage": stage, "detail": detail, "at": Date().timeIntervalSince1970,
                                    "build": AppBuild.label]
        UserDefaults.standard.set(crumb, forKey: key)
        #if os(iOS) || os(tvOS)
        keepFresh()
        #endif
        #if os(tvOS)
        // A film on screen: Cync's connection is left for the family's other devices meanwhile.
        TVCyncUse.filmOpen(true)
        #endif
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
        #if os(iOS) || os(tvOS)
        keeper?.invalidate()
        keeper = nil
        #endif
        #if os(tvOS)
        TVCyncUse.filmOpen(false)
        #endif
    }

    #if os(iOS) || os(tvOS)
    private static var keeper: Timer?

    /// The note's time, renewed every ten seconds for as long as a film is open and the app runs, also while the film
    /// is stopped (Apple's player only says where it is while it plays) and, on the iPhone, while it's in picture in
    /// picture: a film stopped for a while is still a film on screen to the Mac Studio's updater. With the app put
    /// away nothing runs, and the note ages.
    private static func keepFresh() {
        guard keeper == nil else { return }
        keeper = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard var crumb = UserDefaults.standard.dictionary(forKey: key) else {
                    keeper?.invalidate()
                    keeper = nil
                    return
                }
                crumb["at"] = Date().timeIntervalSince1970
                UserDefaults.standard.set(crumb, forKey: key)
            }
        }
    }
    #endif

    /// At launch: what the app was playing when it last ended without the film being closed, if it was.
    /// Once for each time the app runs. The Apple TV asks from its first screen's start-up, which runs again each
    /// time that screen comes back from under a player: a film handed from Apple's player to the app's own then had
    /// its fresh note taken a second later for one left by a run that had ended. It was reported as that and removed,
    /// and for up to ten seconds the Mac Studio's updater saw no film open on that Apple TV.
    static func reportLast() {
        guard !reported else { return }
        reported = true
        guard let c = UserDefaults.standard.dictionary(forKey: key) else { return }
        clear()
        let title = c["title"] as? String ?? "a film", stage = c["stage"] as? String ?? "playing"
        let detail = c["detail"] as? String ?? "", build = c["build"] as? String ?? ""
        let when = (c["at"] as? Double).map { " at " + ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: $0)) } ?? ""
        Diagnostics.shared.notePlayback("The app ended while \(stage) \(title)\(when)" + (build.isEmpty ? "" : " (\(build))")
                                        + (detail.isEmpty ? "" : ": \(detail)"))
    }

    /// The film check's words for the note (`PhoneFilmCheck`): how old it is, or that there's none.
    static var checkWords: String {
        guard let c = UserDefaults.standard.dictionary(forKey: key), let at = c["at"] as? Double else { return "no note of a film open" }
        return String(format: "its note of a film open is %.0f s old", Date().timeIntervalSince1970 - at)
    }

    /// How much more memory the app may take before the system ends it (an iPhone, iPad or Apple TV says).
    static var memoryLeft: String {
        #if os(iOS) || os(tvOS)
        return "\(os_proc_available_memory() >> 20) MB of memory left"
        #else
        return ""
        #endif
    }

    /// How much of the device the app holds when a film stops, for the Macs' log: the memory left, the address space
    /// in use (what mapped files and reserved memory take, which runs out long before the memory does), and how many
    /// files and connections are open. "Cannot allocate memory" with 2 GB of memory free is one of the last two.
    static var resources: String {
        #if os(iOS) || os(tvOS)
        var open = 0
        for fd in 0..<getdtablesize() where fcntl(fd, F_GETFD) != -1 { open += 1 }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let space = result == KERN_SUCCESS ? ", \(info.virtual_size >> 20) MB of address space in use" : ""
        return "\(os_proc_available_memory() >> 20) MB of memory left\(space), \(open) files and connections open"
        #else
        return ""
        #endif
    }

    /// An error and the ones under it, by where each is from and its number ("NSURLErrorDomain -1005 <
    /// NSPOSIXErrorDomain 12"): the words shown say only the innermost one's.
    nonisolated static func trail(_ error: Error?) -> String {
        var parts: [String] = []
        var e = error as NSError?
        for _ in 0..<5 {
            guard let x = e else { break }
            parts.append("\(x.domain) \(x.code)")
            e = x.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.isEmpty ? "none" : parts.joined(separator: " < ")
    }

    /// The device had no room for something (memory or address space, files, network buffers), as opposed to the film
    /// being one that can't be played: letting go of what the film holds and opening it again is worth a try.
    nonisolated static func outOfRoom(_ error: Error?) -> Bool {
        var e = error as NSError?
        for _ in 0..<5 {
            guard let x = e else { return false }
            if x.domain == NSPOSIXErrorDomain, [12, 23, 24, 55].contains(x.code) { return true }   // ENOMEM, ENFILE, EMFILE, ENOBUFS
            e = x.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

#if os(iOS) || os(tvOS)
/// Apple's player (AVPlayerViewController), presented full screen as the TV app's is: its controls come and go, its
/// close button with them; picture in picture (also by itself when leaving the app while it plays), AirPlay, speed,
/// and the Lock Screen's controls. Where it got to is kept for Continue Watching.
@MainActor
final class NativePlayer: NSObject, AVPlayerViewControllerDelegate {
    static let shared = NativePlayer()

    private var controller: PlayerController?
    #if os(tvOS)
    /// A film's player is on screen, over everything (what's under it can't be seen meanwhile). Not one that never got
    /// on screen, nor one put away into picture in picture. The app's own player's screen counts (`OwnPlayer`).
    var isOpen: Bool { controller?.presentingViewController != nil || OwnPlayer.shared.isOpen }

    /// Closes the film showing here, without a word: the app's own player takes over (`OwnPlayer.start`). [next]: what
    /// it shows; the same film there goes on, so it hasn't stopped (`DriveLibrary.playStopped`).
    func closeForAnother(for next: PhonePlay? = nil) {
        let old = controller
        old?.onGone = nil
        old?.delegate = nil
        finish(handedOn: next != nil && next?.key == current?.key)
        // From below, so that anything up over the player goes with it (see the iPhone's, below).
        if let old, let under = old.presentingViewController { under.dismiss(animated: false) }
        // One in picture in picture: its small window goes too, as when the next film opens here (`present`).
        if let old, old.presentingViewController == nil { old.player = nil }
        inPictureInPicture = false
    }
    #endif
    #if os(iOS)
    /// Closes the film showing here, without a word: the app's own player takes over (`PhoneOwnPlayer.start`). [next]:
    /// what it shows; the same film there goes on, so it hasn't stopped (`DriveLibrary.playStopped`).
    func closeForAnother(for next: PhonePlay? = nil) {
        let old = controller
        old?.onGone = nil
        old?.delegate = nil
        finish(handedOn: next != nil && next?.key == current?.key)
        // From below, so that anything up over the player (an alert, a menu) goes with it: a player asked to dismiss
        // while it presents something lets go of only that, and stayed behind the film, black, with nothing in it.
        if let old, let under = old.presentingViewController {
            // Still on its way up (a film handed over as it failed to open): once it has landed. A screen can't be
            // taken down while it's being put up, and stayed under the app's own player's, emptied.
            if old.isBeingPresented, let coming = old.transitionCoordinator {
                coming.animate(alongsideTransition: nil) { [weak old] _ in
                    old?.presentingViewController?.dismiss(animated: false)
                }
            } else {
                under.dismiss(animated: false)
            }
        }
        // One in picture in picture: its small window goes too.
        old?.player = nil
        inPictureInPicture = false
    }
    #endif

    /// The film check's line (`PhoneFilmCheck`): where the film is, how the player stands and what its stream has
    /// asked for. (What the stream is waiting for follows on a line of its own.)
    var checkLine: String? {
        guard let p = player, current != nil else { return nil }
        let item = p.currentItem
        let at = p.currentTime().seconds
        var loaded = at
        for value in item?.loadedTimeRanges ?? [] {
            let range = value.timeRangeValue
            let from = range.start.seconds, to = range.end.seconds
            if from.isFinite, to.isFinite, from <= at + 1, to > loaded { loaded = to }
        }
        let status = item.map { $0.status == .readyToPlay ? "open" : $0.status == .failed ? "failed" : "opening" } ?? "no item"
        var words = "Apple’s player at \(PhonePlayback.clock(at)) (\(Self.standing(p)), \(status), loaded to \(PhonePlayback.clock(loaded))"
        if let item {
            words += ", keeps up \(item.isPlaybackLikelyToKeepUp), full \(item.isPlaybackBufferFull), empty \(item.isPlaybackBufferEmpty)"
        }
        words += "); opened again \(freeze.reopens) times; stream: " + (stream?.askedNow() ?? "none")
        stream?.waiting { waiting in PhoneFilmCheck.say("CHECK   its stream: \(waiting)") }
        return words
    }

    /// Something the film check does to the film, as someone watching would.
    func checkDo(_ what: String, _ value: Double?) {
        guard let p = player else { return }
        switch what {
        case "seek": if let value { p.seek(to: CMTime(seconds: value, preferredTimescale: 600)) }
        case "pause": p.pause()
        case "play": p.play()
        case "handover": if let play = current { _ = toOwnPlayer(play, at: p.currentTime().seconds, asks: nil, why: "asked by the film check") }
        // Held still from here on, the way a player that stopped by itself stands: its stream sound, nothing moving.
        case "stick": checkStuck = true
        default: break
        }
    }

    /// Requests Apple's player has made from two places far apart while the film played. Not those an item makes as
    /// it opens: the file's index and the place the film starts from are far apart for any film resumed part-way,
    /// and an Apple TV made 22 such requests opening one item. Counted with those, a film opened again after the
    /// connection had dropped was taken for one read from two places, and kept for the app's own player from then
    /// on. So each item's requests count from when it first moves.
    private func farNow() -> Int {
        guard let base = farBase else { return farBefore }
        return farBefore + max(0, (stream?.farAsksNow() ?? 0) - base)
    }

    /// The film goes on in the app's own player (`PhoneOwnPlayer`; on Apple TV, `OwnPlayer`), from [seconds] in, when
    /// Apple's player can't be
    /// trusted with it, and starts there from now on:
    ///
    /// - It is reading the film from two places far apart at once ([asks] requests or more made while it did, over
    ///   every stream this viewing has had). On an iPad that went with being handed the same parts over and over and
    ///   stopping for good a few minutes in, nothing said.
    /// - [asks] nil: it has frozen or failed with the stream sound (everything it asked for was there: it's Apple's
    ///   player that stopped). The app's own player reads the film its own way and doesn't share that trouble.
    ///
    /// False (nothing done) for a film that isn't from Drive, for one the app's own player couldn't play a moment
    /// ago, and for one that stopped while the connection or Google was failing (that says nothing about the film in
    /// Apple's player: it's opened again here, `lookForFreeze`). In picture in picture the film stays where it is
    /// (the small window is Apple's player's own), but it's remembered, and goes over as soon as it's back on the
    /// screen.
    private func toOwnPlayer(_ play: PhonePlay, at seconds: Double, asks: Int?, why: String) -> Bool {
        guard case .drive = play.source, play.key.hasPrefix("drive:") else { return false }
        // Not a film playing on another screen (AirPlay): the app's own player can't send its picture there, so the
        // film would leave the TV for this device's screen, and be kept for that player from then on. It's opened
        // again in Apple's player instead (`lookForFreeze`), where it stays on the TV.
        guard player?.isExternalPlaybackActive != true else { return false }
        guard !handingOver else { return true }
        let far = farNow()
        let twoPlaces = far >= max(1, asks ?? 20)
        let sound = stream?.soundNow() == true
        guard twoPlaces || (asks == nil && sound) else { return false }
        let what = twoPlaces ? "is reading it from two places at once" : "has stopped"
        guard !inPictureInPicture else {
            if !owedToOwnPlayer {
                owedToOwnPlayer = true
                #if os(iOS)
                PhoneOwnPlayer.remember(play.key)
                #else
                TVHandOff.remember(play.key)
                #endif
                Diagnostics.shared.notePlayback("\(play.title): Apple’s player \(what) (\(why)) in picture in picture; it goes on in the app’s own player once it’s back on the screen")
            }
            return false
        }
        #if os(iOS)
        guard !PhoneOwnPlayer.hasGivenUp(on: play.key) else { return false }
        PhoneOwnPlayer.remember(play.key)
        #else
        // (Apple TV: the films its own player has are the ones seen to go wrong in Apple's, `TVHandOff`, when
        // Settings doesn't give it every film.)
        guard !OwnPlayer.hasGivenUp(on: play.key) else { return false }
        TVHandOff.remember(play.key)
        #endif
        let place = seconds.isFinite && seconds > 0 ? seconds : play.start
        // (The same play, from here: a catch-up with the family's place that is still asking after it finds it in
        // the other player, `PhonePlayback.catchUp`.)
        var on = play
        on.start = place
        Diagnostics.shared.notePlayback("\(play.title): Apple’s player \(what) (\(why) at \(PhonePlayback.clock(place))); it goes on in the app’s own player, and starts there from now on; the stream: \(stream?.askedNow() ?? "none")")
        // Once this look at the film is over (it's made from inside Apple's player's own watching of it). On an
        // iPhone or iPad with the sound, the subtitles and the speed chosen here, as far as the film has them there.
        handingOver = true
        #if os(iOS)
        // (From the last item what was chosen had reached: one just opened again starts with the file's own sound and
        // no subtitles until they've been carried to it.)
        let now = player?.currentItem
        let item = now?.status == .readyToPlay && reopenPlace == nil ? now : (lastOpened ?? now), from = player
        let speed = player.map { Double($0.rate > 0 ? $0.rate : $0.defaultRate) } ?? 1
        Task { @MainActor [weak self] in
            let chosen = await PhonePlayback.choices(of: item, speed: speed > 0 ? speed : 1)
            // (Closed by someone, or another film started, in that moment: nothing to hand over.)
            guard let self, self.player === from, self.current?.id == play.id else { return }
            PhoneOwnPlayer.handOver(on, chosen)
        }
        #else
        Task { @MainActor in OwnPlayer.start(on) }
        #endif
        return true
    }
    private var player: AVPlayer?
    private var stream: DriveStream?
    private var ticker: Any?
    private var current: PhonePlay?
    private var inPictureInPicture = false
    private var statusWatch: NSKeyValueObservation?
    private var displayWatch: NSKeyValueObservation?
    /// Started playing (the resume point found, Play pressed on the player).
    private var begun = false
    /// The film has been taken to the place it starts from (its first seek has landed, `ready`).
    private var placedAtStart = false
    /// What was chosen in the app's own player for a film it handed back (`present`), taken up as the film starts.
    private var chosenElsewhere: PhonePlayback.Choices?
    /// The film starts paused, waiting for Play, and with the sound and the subtitles picked on this item: one someone
    /// had paused, started again in a new player because its own failed (`reopen`), taken up as it starts (`ready`).
    private var startPaused = false
    private var carriedFrom: AVPlayerItem?
    /// Hears the app being put away (kept from the first film on, as `memoryWatch` is).
    private var awayWatch: NSObjectProtocol?
    /// The file is open, waiting for the player to be on screen.
    private var fileReady = false
    /// The player has finished coming on screen (on Apple TV, the TV has switched to the film's picture mode).
    private var onScreen = false
    /// Starts the film if the player hasn't reported being on screen soon after the file opened.
    private var startAnyway: Task<Void, Never>?
    /// Times the player has been put on screen for this film (tried again if one didn't take).
    private var presentAttempts = 0
    /// Why it can't play, found before the player was on screen (said once it is).
    private var pendingFailure: String?
    /// A copy to offer (Google's daily limit for the file), found before the player was on screen.
    private var pendingOffer: (play: PhonePlay, id: String, words: String?)?
    /// Says so when it hasn't started in time.
    private var watchdog: Task<Void, Never>?
    /// The item playing now.
    private var item: AVPlayerItem?
    /// The player's title and picture for the film.
    private var metadata: [AVMetadataItem] = []
    /// How long the start waited for the TV to change its picture mode (for the Macs' log).
    private var switchWait: Double?
    /// The film whose picture and sound formats have been written down.
    private var formatsNotedFor: UUID?
    /// Times the system has said memory is short during this film, and what listens for it.
    private var memoryWarnings = 0
    private var memoryWatch: NSObjectProtocol?
    /// This film has been seen hopping (`handOffIfHopping`): looked at once.
    private var handedOff = false
    /// Hears the film stop to wait for more of itself, and how many times it has (`PhonePlayback.noteStall`).
    private var stallWatch: NSObjectProtocol?
    private var stalls = 0
    /// Hears the system pause the film (a call, Siri, an alarm, another app's sound), and the sound coming back.
    private var rateWatch: NSObjectProtocol?
    private var interruptWatch: NSObjectProtocol?
    /// The system paused the film while it played: it plays again when the system says it may.
    private var pausedBySystem = false
    /// After a memory warning, when the player's and the stream's room come back (two minutes with no more warnings).
    private var roomBack: Task<Void, Never>?
    /// Looks at the film every second once it has started, for a freeze (`FilmFreeze`): a film that should be playing,
    /// with nothing moving and nothing more of it arriving. On an iPad films stopped a few minutes in and stayed
    /// stopped, the player still up, until they were closed.
    private var freezeWatch: Task<Void, Never>?
    private var freeze = NativePlayer.freshFreeze()
    /// A film standing still with nothing arriving is acted on after fifteen seconds on an iPhone or iPad (where
    /// films froze), twenty on an Apple TV.
    private static func freshFreeze() -> FilmFreeze {
        #if os(iOS)
        return FilmFreeze(reopenAfter: 15, reopensAtMost: reopensAtMost)
        #else
        return FilmFreeze(reopensAtMost: reopensAtMost)
        #endif
    }
    /// How many times a film is opened again before it's said why it can't go on: with the connection gone that is
    /// about two minutes of trying (each new stream tries for half a minute), every quarter of a minute on an iPhone
    /// or iPad, every twenty seconds on an Apple TV. (Five on an iPhone or iPad gave up after a minute and a half.)
    #if os(iOS)
    private static let reopensAtMost = 7
    #else
    private static let reopensAtMost = 5
    #endif
    /// The film check is holding the film still, as a player that has stopped by itself would (`checkDo`).
    private var checkStuck = false
    /// The player stopped by itself (it couldn't go on): still a film that should be playing, not one someone paused.
    private var stoppedItself = false
    /// Someone paused the film (the player was asked to stop): it stays stopped whatever is done for it meanwhile.
    private var pausedBySomeone = false
    #if os(iOS)
    /// When the film last stopped with no reason given, and when headphones or a speaker last went away (the stop
    /// that comes with that is theirs: `watchPauses`).
    private var unexplainedStopAt: Date?
    private var routeLostAt: Date?
    private var routeWatch: NSObjectProtocol?
    #endif
    /// Stops written in the Macs' log for this film (a handful: dragging along the film makes one each time).
    private var stopsNoted = 0
    /// Times the film has stopped to wait with nothing owed to it, on a connection well faster than the film
    /// (`watchStalls`).
    private var idleStalls = 0
    /// Where the film was as it was opened again, until the new item is open there.
    private var reopenPlace: Double?
    /// What the streams let go of when the film was opened again had brought, and had counted of requests made while
    /// the player read two places far apart (each new one counts from nothing).
    private var broughtBefore: Int64 = 0
    private var farBefore = 0
    /// The stream's count of those requests when the item now playing first moved (nil until it has), and where the
    /// film was at the look before this one (`farNow`).
    private var farBase: Int?
    private var farLookedAt: Double?
    /// Where the film last was while it was open and had found its place: where it's opened again, or handed on from,
    /// when its player can't say.
    private var lastPlace: Double = 0
    /// The last item of this film that opened: what's chosen on it (sound, subtitles) is carried to the next.
    private var lastOpened: AVPlayerItem?
    /// The film has moved from where it was started: only then is where it got to kept (`report`).
    private var leftStart = false
    /// The place last kept for this film (`report`): the same place isn't stamped again as the family's newest.
    private var reported: Double?
    /// What there is to say of an item that failed part-way, if opening the film again doesn't help.
    private var failedWords: String?
    /// Hears an item give up before its end.
    private var gaveUpWatch: NSObjectProtocol?
    /// It became one of the app's own player's films while in picture in picture (where it can't change players):
    /// it goes there as soon as it's back on the screen.
    private var owedToOwnPlayer = false
    /// The film is on its way to the app's own player (what's chosen here is being read for it): not sent twice.
    private var handingOver = false
    #if os(tvOS)
    /// Apple TV: what the player's title and info panel say about the film in words (`describe`), and its picture once
    /// that has come (`artwork`). Together they are `metadata`, whichever comes first.
    private var infoItems: [AVMetadataItem] = []
    private var artItem: AVMetadataItem?
    /// The episode after the one playing, when the library knows it.
    private var nextUp: PlayAction?
    /// Next Episode is showing over the picture.
    private var offeringNext = false
    #endif
    /// Hears a film play to its end (kept from the first film on, as `memoryWatch` is).
    private var endWatch: NSObjectProtocol?

    private static func titleItem(_ title: String) -> AVMetadataItem {
        let t = AVMutableMetadataItem()
        t.identifier = .commonIdentifierTitle
        t.value = title as NSString
        t.extendedLanguageTag = "und"
        return t
    }

    #if os(tvOS)
    /// One line of the Apple TV player's info panel.
    private static func infoItem(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
        let t = AVMutableMetadataItem()
        t.identifier = identifier
        t.value = value as NSString
        t.extendedLanguageTag = "und"
        return t
    }

    /// What the player says about [info] in words: its name over the bar with a line under it (a film's year; an
    /// episode's season, number and name under its show's), and in the info panel [story], the genre and, for an
    /// episode, its show's year.
    private static func infoItems(_ info: DriveLibrary.PlayerInfo, story: String?) -> [AVMetadataItem] {
        var out = [titleItem(info.title)]
        // A film's line is just its year. The player shows a year beside that line by itself (from the film's date),
        // so the year sent as the line too showed twice: "2019 · 2019". A film's year goes as its date only.
        let filmYear = info.year == nil ? info.subtitle.flatMap { Int($0) } : nil
        if filmYear == nil, let line = info.subtitle, !line.isEmpty { out.append(infoItem(.iTunesMetadataTrackSubTitle, line)) }
        if let story, !story.isEmpty { out.append(infoItem(.commonIdentifierDescription, story)) }
        if !info.genres.isEmpty { out.append(infoItem(.quickTimeMetadataGenre, info.genres.prefix(2).joined(separator: ", "))) }
        // A date in the middle of the year, so no time zone shows the year before or after.
        if let year = info.year ?? filmYear { out.append(infoItem(.commonIdentifierCreationDate, "\(year)-07-01T12:00:00Z")) }
        return out
    }

    /// Apple TV: what the library knows about the film goes into the player's title and info panel: its story, year
    /// and genre, and for an episode its show, season and number. At once from what's kept here; an episode's own
    /// story, and the episode after it (for Next Episode), once they've been looked up.
    private func describe(_ play: PhonePlay) {
        nextUp = nil
        offeringNext = false
        artItem = nil
        guard let info = DriveLibrary.shared.playerInfo(play.key) else {
            // The library can't say what it is (a film from a TV, one in a collection): its name, as before.
            infoItems = [Self.titleItem(play.title)]
            metadata = infoItems
            return
        }
        infoItems = Self.infoItems(info, story: info.story)
        metadata = infoItems
        Task { @MainActor [weak self] in
            let more = await DriveLibrary.shared.playerDetails(play.key)
            guard let self, self.current?.id == play.id else { return }
            if let story = more.story, !story.isEmpty {
                self.infoItems = Self.infoItems(info, story: story)
                self.metadata = self.infoItems + (self.artItem.map { [$0] } ?? [])
                self.item?.externalMetadata = self.metadata
            }
            self.nextUp = more.next
            self.offerNext()
        }
    }

    /// Apple TV: Next Episode over the picture for the last part of an episode, when the library knows the one after
    /// it: its last twentieth, three minutes at most. By then the episode counts as watched (`DriveLibrary.played`),
    /// so going on to the next leaves this one done. Looked at as it plays (with where it has got to) and whenever
    /// it's moved to another place.
    private func offerNext() {
        guard let c = controller, let p = player else { return }
        var near = false
        if nextUp != nil, begun, let length = p.currentItem?.duration.seconds, length.isFinite, length > 0 {
            let left = length - p.currentTime().seconds
            near = left.isFinite && left > 0 && left <= min(length * 0.05, 180)
        }
        guard near != offeringNext else { return }
        offeringNext = near
        if near {
            c.contextualActions = [UIAction(title: "Next Episode") { [weak self] _ in self?.playNext() }]
        } else {
            c.contextualActions = []
        }
    }

    /// Next Episode was chosen: the episode after this one, started as Play starts any other (this one closes first,
    /// with where it got to kept). Once the button's own press is over: it belongs to the player being closed.
    private func playNext() {
        guard let next = nextUp, let play = PhonePlayback.play(next, fleet: Fleet.shared) else { return }
        // Asked once (a second press while it closes starts nothing more).
        nextUp = nil
        // In the app's own player when it's one of its films (`OwnPlayer`), else here; with the family's latest place
        // for it, as Play has (`PlayRouter.start`), so this device's older one isn't kept over another's.
        Task { @MainActor in
            OwnPlayer.start(play)
            PhonePlayback.catchUp(play, fromStart: false)
        }
    }

    /// Start Over, in the player's bar: from the beginning, playing.
    private func startOver() {
        guard begun, let p = player else { return }
        p.seek(to: .zero)
        p.play()
    }
    #endif

    /// The film played to its end. The player closes, back to the page it was started from. Nothing is marked here:
    /// closing keeps where it got to (`finish`), and a film that got to its end is marked watched by that.
    private func playedToEnd(_ ended: AVPlayerItem?) {
        guard let ended, ended === item, let c = controller, !c.isBeingDismissed else { return }
        #if os(iOS)
        guard !inPictureInPicture, c.presentedViewController == nil, !comingUp(c) else { closeOnceClear(ended, c); return }
        #endif
        guard let under = c.presentingViewController else { return }
        // (At once with the app put away, the film playing on another screen: there's no one to see it slide.)
        under.dismiss(animated: UIApplication.shared.applicationState != .background)
    }

    #if os(iOS)
    /// The film got to its end where its player can't close yet: in picture in picture (its small window stays, on the
    /// last frame, for whoever is watching to close), under something up over it (a camera opened from an alert would
    /// go with it), or still on its way up. It closes once it's back on the screen with nothing over it, unless
    /// someone has gone back in the film or played it again meanwhile.
    private func closeOnceClear(_ ended: AVPlayerItem, _ c: PlayerController) {
        // (Nothing of it is left for the app's own player to go on with once it's back.)
        owedToOwnPlayer = false
        Task { @MainActor [weak self, weak c] in
            while true {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, let c, self.controller === c, self.item === ended, let p = self.player, p.rate == 0,
                      p.currentTime().seconds >= ended.duration.seconds - 1 else { return }
                if self.inPictureInPicture || c.presentedViewController != nil || self.comingUp(c) { continue }
                self.playedToEnd(ended)
                return
            }
        }
    }
    #endif

    /// [chosen]: the sound, the subtitles and the speed chosen in the app's own player, for a film it hands back
    /// part-way (`PhoneOwnPlayer.giveToApple`). [paused]: it waits, paused where it starts, for someone to press Play;
    /// [carrying]: the item whose very sound track and subtitles it takes up (both for a film started again in a new
    /// player because its own failed under it: `reopen`).
    func present(_ play: PhonePlay, chosen: PhonePlayback.Choices? = nil, paused: Bool = false, carrying: AVPlayerItem? = nil) {
        // One still showing (another Play while it's up, or one in picture in picture): closed first, without it
        // telling this one it has gone when it finishes going (that would stop the new one). The same film started
        // again goes on, so it hasn't stopped (`DriveLibrary.playStopped`).
        let old = controller
        old?.onGone = nil
        old?.delegate = nil
        finish(handedOn: current?.key == play.key)
        chosenElsewhere = chosen
        startPaused = paused
        carriedFrom = carrying
        placedAtStart = false
        // (From below, so that anything up over the old player goes with it.)
        if let old, let under = old.presentingViewController { under.dismiss(animated: false) }
        // One in picture in picture: its small window goes too (it stayed up, black, with nothing in it).
        if let old, old.presentingViewController == nil { old.player = nil }
        inPictureInPicture = false
        begun = false
        // What the freeze watch keeps of a film starts afresh with each one. (Kept from the film before, a film
        // Apple's player couldn't open was handed to the app's own player at the place that one was left at.)
        lastPlace = play.start > 5 ? play.start : 0
        lastOpened = nil
        leftStart = false
        reported = nil
        reopenPlace = nil
        broughtBefore = 0
        farBefore = 0
        farBase = nil
        farLookedAt = nil
        idleStalls = 0
        failedWords = nil
        owedToOwnPlayer = false
        handingOver = false
        stoppedItself = false
        pausedBySomeone = false
        fileReady = false
        onScreen = false
        presentAttempts = 0
        pendingFailure = nil
        #if os(tvOS)
        // Camera tiles no page shows any more (Home left for Watch) let go now, not two minutes on: their pictures
        // came down the same connection as the film's first minutes.
        CameraStreams.shared.filmStarting()
        #endif
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .moviePlayback)
        // Activating can take a moment; not on the main thread, where the player is being shown. (After the last
        // film's sound was switched off, if it was just now: `letSoundGo`.)
        Self.soundQueue.async { try? audio.setActive(true) }
        let item: AVPlayerItem
        switch play.source {
        case .url(let u):
            item = AVPlayerItem(url: u)
        case .drive(let id):
            // Always answered request by request (DriveStream), which asks Google for a piece of the film at a
            // time. Drive's own address is no longer handed to the player: fetching by itself it asks Google for
            // the whole rest of the film again and again, and Google then refused the big films for the day.
            let s = DriveStream(fileID: id, name: play.title)
            stream = s
            item = AVPlayerItem(asset: s.asset())
        }
        metadata = [Self.titleItem(play.title)]
        #if os(tvOS)
        // Apple TV: with what the library knows about it, for the player's info panel.
        describe(play)
        #endif
        item.externalMetadata = metadata
        memoryWarnings = 0
        handedOff = false
        PlayCrumb.note(play.title, "opening", detail: PlayCrumb.memoryLeft)
        if memoryWatch == nil {
            memoryWatch = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                                 object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.memoryShort() }
            }
        }
        if awayWatch == nil {
            awayWatch = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.putAway() }
            }
        }
        // A film that plays to its end closes the player (it stayed on its last frame). Heard for every item, since the
        // one playing can change mid-film; `playedToEnd` acts only on the one playing now.
        if endWatch == nil {
            endWatch = NotificationCenter.default.addObserver(forName: Notification.Name.AVPlayerItemDidPlayToEndTime,
                                                              object: nil, queue: .main) { [weak self] note in
                let ended = note.object as? AVPlayerItem
                MainActor.assumeIsolated { self?.playedToEnd(ended) }
            }
        }

        PhonePlayback.quickStart(item)

        let p = AVPlayer(playerItem: item)
        if PhoneFilmCheck.on, PhoneFilmCheck.mute { p.isMuted = true }
        player = p
        current = play
        stalls = 0
        watchStalls(item, p, play)
        watchPauses(p, play)
        // An episode's season, listed as it starts (from Continue Watching it plays without its show's page): the one
        // after it then goes in Continue Watching as this one ends, on every device (`DriveLibrary.listSeason`).
        Task { await DriveLibrary.shared.listSeason(of: play.key) }
        // The file starts loading now, while the title's page closes and the player comes up.
        PhonePlayback.seekAhead(p, play)
        watch(item, p, play)
        let c = PlayerController()
        c.player = p
        c.delegate = self
        c.allowsPictureInPicturePlayback = true
        #if os(iOS)
        c.canStartPictureInPictureAutomaticallyFromInline = true
        c.updatesNowPlayingInfoCenter = true
        #endif
        #if os(tvOS)
        // The TV switches to the film's frame rate and dynamic range (Match Content), which the start waits for.
        c.appliesPreferredDisplayCriteriaAutomatically = true
        // Start Over, in the player's bar beside its own controls (a bar of pictures, so it has one).
        c.transportBarCustomMenuItems = [UIAction(title: "Start Over", image: UIImage(systemName: "arrow.counterclockwise")) { [weak self] _ in
            self?.startOver()
        }]
        #endif
        c.modalPresentationStyle = .fullScreen
        c.onGone = { [weak self] in self?.closed() }
        controller = c
        ticker = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 10, preferredTimescale: 1), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.report()
                self?.crumb()
                #if os(tvOS)
                self?.offerNext()
                self?.handOffIfHopping()
                #endif
            }
        }
        if let art = play.art { poster(art, on: c, play: play) }
        watchdog = Task { @MainActor [weak self] in
            // Until it's playing (its first frame), or said why not. Only the time with the app on screen counts: Play
            // pressed and the iPad locked straight away was "It didn't start within 30 seconds", and the film closed.
            var looked = 0
            while looked < PhonePlayback.startLimit * 10 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self, self.player === p else { return }
                if p.timeControlStatus == .playing {
                    // (Not while memory is short: `memoryShort` keeps a quarter of a minute ahead for two minutes.)
                    if self.roomBack == nil { PhonePlayback.playing(self.item ?? item) }
                    return
                }
                // Said why (`watch`).
                if (self.item ?? item).status == .failed { return }
                // A film someone paused as it loaded (or whose sound the system took) waits for them, and has the
                // whole half minute again once it's asked to play: counted on, it was closed with "It didn't start
                // within 30 seconds" over a film that only needed Play.
                if self.pausedBySomeone || self.pausedBySystem {
                    looked = 0
                } else if UIApplication.shared.applicationState == .active {
                    looked += 1
                }
            }
            guard let self, self.player === p else { return }
            // In the Macs' log: a film that never started here left no line at all.
            let opened = (self.item ?? item).status == .readyToPlay ? "its file open" : "its file not open yet"
            Diagnostics.shared.notePlayback("\(play.title): Apple’s player didn’t start it within \(PhonePlayback.startLimit) seconds (\(opened); the stream: \(self.stream?.askedNow() ?? "none"))")
            #if os(iOS)
            // An iPad, with everything Apple's player asked for handed to it (it isn't the connection that it waits
            // for): the app's own player has the film, as it has one that stops part-way, instead of the film not
            // playing at all. (It stood there on its picture with a Play button that did nothing, then said it hadn't
            // started; on the iPad Apple's player is the one that can't keep the family's films going.)
            if UIDevice.current.userInterfaceIdiom == .pad,
               self.toOwnPlayer(play, at: play.start, asks: nil, why: "didn’t start within \(PhonePlayback.startLimit) seconds") {
                self.gaveUnstarted = play.id
                return
            }
            #endif
            self.failed(PhonePlayback.slowerThanFilm(self.stream, self.item ?? item) ?? PhonePlayback.tooSlow)
        }
        show(c, tries: 0)
    }

    #if os(iOS)
    /// The film Apple's player last handed to the app's own player without having started it (`present`'s watch on
    /// its start).
    private var gaveUnstarted: UUID?

    /// Whether [play] is one Apple's player couldn't start and handed to the app's own player: if that one can't start
    /// it either, it says so, instead of passing the film back here for another half minute of nothing
    /// (`PhoneOwnPlayer.giveToApple`).
    func couldntStart(_ play: PhonePlay) -> Bool { gaveUnstarted == play.id }
    #endif

    /// Hears [item] stop to wait for more of itself: written in the Macs' log with what the stream was waiting for.
    private func watchStalls(_ item: AVPlayerItem, _ p: AVPlayer, _ play: PhonePlay) {
        if let w = stallWatch { NotificationCenter.default.removeObserver(w) }
        stallWatch = NotificationCenter.default.addObserver(forName: Notification.Name.AVPlayerItemPlaybackStalled, object: item,
                                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player === p else { return }
                self.stalls += 1
                PhonePlayback.noteStall(play.title, at: p.currentTime().seconds, count: self.stalls, stream: self.stream)
                // Stopped to wait with everything it asked for already handed to it, on a connection that brings the
                // film at twice the speed it plays or more: it isn't the connection, it's Apple's player that can't
                // keep this film going. (An iPad: The Gorge, which needs 3 Mb/s, stopped 13 times in a viewing on a
                // connection that brought it at 193, handed 626 MB for 251 MB of film.) The third such stop in a
                // viewing, the app's own player has it.
                guard self.begun, let s = self.stream, !s.owingNow(), s.recentFailure == nil,
                      let r = PhonePlayback.rates(s, self.item), r.fastest >= r.needs * 2 else { return }
                self.idleStalls += 1
                if self.idleStalls >= 3 {
                    _ = self.toOwnPlayer(play, at: p.currentTime().seconds, asks: nil,
                                         why: "stopped to wait \(self.idleStalls) times with nothing owed to it")
                }
            }
        }
        // An item that gives up part-way: the player stops by itself, its item still open. Still a film that should
        // be playing (`lookForFreeze`), not one someone paused.
        if let w = gaveUpWatch { NotificationCenter.default.removeObserver(w) }
        gaveUpWatch = NotificationCenter.default.addObserver(forName: Notification.Name.AVPlayerItemFailedToPlayToEndTime, object: item,
                                                             queue: .main) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated {
                guard let self, self.player === p, self.begun else { return }
                self.stoppedItself = true
                Diagnostics.shared.notePlayback("\(play.title): the player gave up at \(PhonePlayback.clock(p.currentTime().seconds)), before the film’s end (\(PlayCrumb.trail(error)))")
            }
        }
    }

    /// The system pausing the film: written in the Macs' log with why, and when its sound was taken (a call, Siri, an
    /// alarm, another app's sound beside it on the iPad), played again once the system says it may. A film paused that
    /// way stayed paused, its play button showing, until someone pressed it.
    private func watchPauses(_ p: AVPlayer, _ play: PhonePlay) {
        pausedBySystem = false
        if let w = rateWatch { NotificationCenter.default.removeObserver(w) }
        rateWatch = NotificationCenter.default.addObserver(forName: AVPlayer.rateDidChangeNotification, object: p,
                                                           queue: .main) { [weak self] note in
            let reason = PhonePlayback.reason(note)
            MainActor.assumeIsolated {
                guard let self, self.player === p, self.begun else { return }
                // Playing again (pressed, or played again here): nothing to bring back.
                guard p.rate == 0 else {
                    self.pausedBySystem = false
                    self.stoppedItself = false
                    self.pausedBySomeone = false
                    return
                }
                guard let why = PhonePlayback.systemPause(reason) else {
                    let asked = reason == AVPlayer.RateDidChangeReason.setRateCalled
                    if asked { self.pausedBySomeone = true }
                    let length = p.currentItem?.duration.seconds ?? 0, at = p.currentTime().seconds
                    let atEnd = length.isFinite && length > 0 && at >= length - 1
                    #if os(iOS)
                    // Stopped part-way with no one asking and no reason the system names: the player's own doing,
                    // looked at as a film that should be playing (`lookForFreeze`), unless headphones or a speaker
                    // went away just then (that stop is theirs, and stays).
                    if !asked, !atEnd {
                        if let lost = self.routeLostAt, Date().timeIntervalSince(lost) < 3 {
                            self.pausedBySomeone = true
                        } else {
                            self.stoppedItself = true
                            self.unexplainedStopAt = Date()
                        }
                    }
                    #endif
                    // Pressed, or stopped for a reason the system has no name for: written down too, so a film found
                    // stopped says how it came to be (its end is no stop worth a line).
                    if !atEnd, self.stopsNoted < 12 {
                        self.stopsNoted += 1
                        Diagnostics.shared.notePlayback("\(play.title): stopped at \(PhonePlayback.clock(at)) (\(reason?.rawValue ?? "no reason given"))")
                    }
                    return
                }
                if reason == AVPlayer.RateDidChangeReason.audioSessionInterrupted { self.pausedBySystem = true }
                // Stopped by the player, not by anyone: looked at as a film that should be playing (`lookForFreeze`).
                if reason == AVPlayer.RateDidChangeReason.setRateFailed { self.stoppedItself = true }
                // Paused as the app was put away: it doesn't play again by itself, so it waits for Play as one someone
                // paused. (Taken for one meant to be playing, an iPad woken with its item failed opened it again
                // playing, or handed it to the app's own player, which started it, with nobody there.)
                if reason == AVPlayer.RateDidChangeReason.appBackgrounded { self.pausedBySomeone = true }
                Diagnostics.shared.notePlayback("\(play.title): paused at \(PhonePlayback.clock(p.currentTime().seconds)) by the system: \(why)")
            }
        }
        #if os(iOS)
        if routeWatch == nil {
            routeWatch = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                                                queue: .main) { [weak self] note in
                let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
                MainActor.assumeIsolated {
                    guard let self, reason == .oldDeviceUnavailable else { return }
                    self.routeLostAt = Date()
                    // Headphones taken out a moment after the film stopped with no reason given: that stop was theirs.
                    if let at = self.unexplainedStopAt, Date().timeIntervalSince(at) < 3, self.stoppedItself {
                        self.stoppedItself = false
                        self.pausedBySomeone = true
                    }
                }
            }
        }
        #endif
        guard interruptWatch == nil else { return }
        interruptWatch = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                                                queue: .main) { [weak self] note in
            let kind = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap { AVAudioSession.InterruptionType(rawValue: $0) }
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
            MainActor.assumeIsolated { self?.interrupted(kind, mayResume: options.contains(.shouldResume)) }
        }
    }

    /// The film's sound was taken ([kind] began) or given back ([kind] ended; [mayResume]: the system says it may play
    /// again). A film that was playing as it was taken plays again; one someone had paused stays paused.
    private func interrupted(_ kind: AVAudioSession.InterruptionType?, mayResume: Bool) {
        guard let p = player, begun, let kind else { return }
        switch kind {
        case .began:
            if p.rate != 0 || p.timeControlStatus != .paused { pausedBySystem = true }
        case .ended:
            guard pausedBySystem else { return }
            pausedBySystem = false
            // The system doesn't say it may play again: it stays paused, waiting for Play as one someone paused (not
            // started again by a reopen, or by the app's own player, as if it were meant to be playing).
            guard mayResume, let play = current else { pausedBySomeone = true; return }
            p.play()
            Diagnostics.shared.notePlayback("\(play.title): played again at \(PhonePlayback.clock(p.currentTime().seconds)) once its sound came back")
        @unknown default:
            break
        }
    }

    /// The file opening, or failing (said with Google's own reason when it gave one), for as long as it plays.
    private func watch(_ item: AVPlayerItem, _ p: AVPlayer, _ play: PhonePlay) {
        self.item = item
        statusWatch?.invalidate()
        let which = ObjectIdentifier(item)
        statusWatch = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            guard status != .unknown else { return }
            let words = status == .failed ? PhonePlayback.failure(item.error, play) : nil
            let code = PhonePlayback.errorTrail(item)
            Task { @MainActor in
                guard let self, self.player === p, let now = self.item, ObjectIdentifier(now) == which else { return }
                if let words {
                    // Google's own reason when it refused the file, else what the stream heard from Google or the
                    // connection (the player passes on only a number).
                    let refusal = self.stream?.refusalNow()
                    let heard = self.stream?.recentFailure
                    let detail = (heard as NSError?).map { ", \($0.domain) \($0.code)" } ?? ""
                    Diagnostics.shared.notePlayback("\(play.title): couldn’t play (\(code)\(detail))" + (refusal.map { ": \($0)" } ?? ""))
                    // Google's daily limit for the file: a copy of it may play (not asked of a copy that was refused too).
                    if self.stream?.overLimitNow() == true, case .drive(let id) = play.source, play.copyOf == nil {
                        self.overLimit(play, id: id, words: refusal ?? words)
                        return
                    }
                    // Saved over in Drive since its start was fetched ahead, before it had started: opened again on a
                    // new stream, which asks Google for the new file's start (`DriveStream.savedOverNow`), and started
                    // as it opens. (Said to be one that couldn't be played here, as a film failing at its start is.)
                    if refusal == nil, !self.begun, self.stream?.savedOverNow() == true {
                        Diagnostics.shared.notePlayback("\(play.title): saved over in Drive as it opened: opened again")
                        self.reopen(p, play, at: self.reopenPlace ?? play.start, playing: false)
                        return
                    }
                    // Not Google refusing the file: before anything is said, the app's own player has it from where
                    // it was (it reads and decodes the film itself). Where that can't be (not a film from Drive, in
                    // picture in picture, one the app's own player just gave up on), a film that had started is
                    // opened again here a few seconds on (`lookForFreeze`), and why is said only if that doesn't help.
                    // (A film someone has paused stays here, paused: the app's own player would start it playing.)
                    if refusal == nil, self.begun || heard == nil {
                        self.failedWords = heard.map { PhonePlayback.failure($0, play) } ?? words
                        let at = self.reopenPlace ?? (self.lastPlace > 0 ? self.lastPlace : play.start)
                        if !(self.begun && self.pausedBySomeone),
                           self.toOwnPlayer(play, at: at, asks: nil, why: "couldn’t play, \(code)") { return }
                        if self.begun { return }
                    }
                    self.failed(refusal ?? heard.map { PhonePlayback.failure($0, play) } ?? words)
                } else {
                    // What the film's picture and sound are, once for each film played.
                    if self.formatsNotedFor != play.id {
                        self.formatsNotedFor = play.id
                        #if os(tvOS)
                        let matches = self.controller?.viewIfLoaded?.window?.avDisplayManager.isDisplayCriteriaMatchingEnabled
                        let also = matches == nil ? "" : matches == true
                            ? "; the Apple TV matches the film’s picture mode"
                            : "; the Apple TV keeps its own picture mode (Match Content is off)"
                        #else
                        let also = ""
                        #endif
                        PhonePlayback.noteFormats(of: now, title: play.title, also: also)
                    }
                    self.ready(p, play)
                }
            }
        }
    }

    /// Where the film has got to and how the memory stands, kept in case the app is ended in the middle (`PlayCrumb`).
    private func crumb() {
        guard let p = player, let play = current else { return }
        let pos = p.currentTime().seconds
        var bits = [String(format: "%.0f s in", pos.isFinite ? pos : 0), PlayCrumb.memoryLeft]
        if memoryWarnings > 0 { bits.append(memoryWarnings == 1 ? "1 memory warning" : "\(memoryWarnings) memory warnings") }
        if let s = stream { bits.append("asked Google for \(s.askedNow())") }
        PlayCrumb.note(play.title, begun ? "playing" : "opening", detail: bits.filter { !$0.isEmpty }.joined(separator: ", "))
    }

    /// The system says memory is short while a film plays: less of the film is kept, by the stream and by the player
    /// (a quarter of a minute ahead instead of a whole one), rather than the app being ended in the middle of it.
    private func memoryShort() {
        guard let p = player else { return }
        memoryWarnings += 1
        stream?.shrink()
        item?.preferredForwardBufferDuration = 15
        crumb()
        // In the Macs' log (the first few): a film that stops soon after one of these, or as its minute ahead comes
        // back two minutes on, shows it there.
        if memoryWarnings <= 3, let play = current {
            Diagnostics.shared.notePlayback("\(play.title): memory warning at \(PhonePlayback.clock(p.currentTime().seconds)) (\(PlayCrumb.memoryLeft)): a quarter of a minute kept ahead")
        }
        // Two minutes with no more warnings: the minute ahead again. (Kept at a quarter of one for the rest of the
        // film, a passing warning left a big film stopping to wait whenever Google was slow for a moment.)
        roomBack?.cancel()
        roomBack = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            guard let self, !Task.isCancelled, self.player === p else { return }
            // (Memory short is while this is set: the first frame and a film opened again keep to a quarter of a
            // minute meanwhile, `watchdog` and `reopen`.)
            self.roomBack = nil
            self.stream?.grow()
            if self.begun, let now = self.item { PhonePlayback.playing(now) }
            if let play = self.current {
                Diagnostics.shared.notePlayback("\(play.title): two minutes without a memory warning at \(PhonePlayback.clock(p.currentTime().seconds)): a minute kept ahead again")
            }
        }
    }

    /// How it went, for the Macs' diagnostics log: which way it was read, how long it took to start, stalls,
    /// dropped frames and how fast Drive sent it; and for a film read from Drive, how much Google was asked for
    /// (what its daily limit for a file counts).
    private func notePlayback(_ p: AVPlayer, _ play: PhonePlay) {
        // What the film needs each second, beside how fast it arrived (in what was asked of Google).
        let needs = PhonePlayback.rates(stream, p.currentItem).map { String(format: ", the film needs %.0f Mb/s", $0.needs) } ?? ""
        let asked = stream.map { "asked Google for \($0.askedNow())\(needs)" }
        guard let events = p.currentItem?.accessLog()?.events, !events.isEmpty else {
            // The player keeps no figures of its own for a film it was handed piece by piece.
            if let asked { Diagnostics.shared.notePlayback("\(play.title) via request by request: \(asked)") }
            return
        }
        let stalls = events.reduce(0) { $0 + max(0, $1.numberOfStalls) }
        let dropped = events.reduce(0) { $0 + max(0, $1.numberOfDroppedVideoFrames) }
        let speed = events.last.map { max(0, $0.observedBitrate) / 1_000_000 } ?? 0
        let start = events.first.map { max(0, $0.startupTime) } ?? 0
        let via = stream != nil ? "request by request" : "a download or the TV"
        let mode = switchWait.map { String(format: ", %.1f s for the TV’s picture mode", $0) } ?? ""
        Diagnostics.shared.notePlayback("\(play.title) via \(via): started in \(String(format: "%.1f", start)) s\(mode), \(stalls) stalls, \(dropped) dropped frames, \(String(format: "%.0f", speed)) Mb/s" + (asked.map { ", \($0)" } ?? ""))
    }

    /// The file is open: to the resume point and playing.
    /// Playing starts only once the player is on screen: started under the sliding-in player (and, on Apple TV,
    /// before the TV switches to the film's 4K or HDR mode) its first seconds stuttered.
    private func ready(_ p: AVPlayer, _ play: PhonePlay) {
        fileReady = true
        guard !begun else { return }
        guard onScreen else {
            // The player not reported on screen yet: two seconds, then it plays anyway if it is up (a presentation
            // that never reports back must never keep the film from starting), else once it's up (one put up again
            // later: never a film playing with nothing on screen to stop it).
            startAnyway?.cancel()
            startAnyway = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                for _ in 0..<30 {
                    guard let self, !Task.isCancelled, self.player === p, !self.begun else { return }
                    if self.controller?.presentingViewController != nil {
                        self.onScreen = true
                        self.ready(p, play)
                        return
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            return
        }
        startAnyway?.cancel()
        startAnyway = nil
        begun = true
        watchForFreeze(p, play)
        // One someone had paused, started again in a new player (`reopen`): it stays paused where it is, waiting for
        // Play, as a film someone paused does (unless Play was pressed while it opened).
        let paused = startPaused
        startPaused = false
        if paused, p.rate == 0 { pausedBySomeone = true }
        #if os(tvOS)
        let c = controller
        #endif
        Task { @MainActor [weak self] in
            // The resume point first, so what's fetched from there comes in while the TV changes its picture mode.
            await PhonePlayback.toResumePoint(p, play)
            #if os(tvOS)
            var waited: Double?
            if let c { waited = await Self.displaySettled(c) }
            #endif
            guard let self, self.player === p else { return }
            self.placedAtStart = true
            #if os(tvOS)
            self.switchWait = waited
            #endif
            // The very sound track and subtitles of the item it was started again from (`reopen`), as a film opened
            // again in the same player keeps them: waited for two seconds at most, as there.
            if let from = self.carriedFrom, let item = p.currentItem {
                self.carriedFrom = nil
                let carried = Task { await PhonePlayback.carryChoices(from: from, to: item) }
                await PhonePlayback.wait(for: carried, atMost: 2)
                guard self.player === p else { return }
            }
            // What was chosen in the app's own player, for a film it handed back: waited for two seconds at most
            // (an item that never answers must not keep the film from starting).
            if let chosen = self.chosenElsewhere, let item = p.currentItem {
                self.chosenElsewhere = nil
                let picked = Task { await PhonePlayback.apply(chosen, to: item) }
                await PhonePlayback.wait(for: picked, atMost: 2)
                guard self.player === p else { return }
                if chosen.speed != 1, chosen.speed >= 0.5, chosen.speed <= 2 { p.defaultRate = Float(chosen.speed) }
            }
            // (Paused: it's there, at its place, for Play.)
            guard !paused else { return }
            PhonePlayback.startPlaying(p)
        }
    }

    #if os(tvOS)
    /// Match Content: once the film is open with the player on screen, AVKit asks the TV for the film's frame rate and
    /// dynamic range, and the TV switches, its picture dark for a second or a few. A film already playing meanwhile
    /// lost or stuttered its first seconds (the Android TVs don't switch). So it waits for AVKit to ask, for a switch
    /// to begin (a moment: none does when the TV is in that mode already) and for it to end, ten seconds at most; twice
    /// at most (the TV still going back from the last film's mode, then this one's). The seconds the switching took,
    /// nil when there was none.
    private static func displaySettled(_ c: AVPlayerViewController) async -> Double? {
        guard let display = c.viewIfLoaded?.window?.avDisplayManager, display.isDisplayCriteriaMatchingEnabled else { return nil }
        var looks = 0
        while display.preferredDisplayCriteria == nil, !display.isDisplayModeSwitchInProgress, looks < 10 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            looks += 1
        }
        var took: Double?
        for _ in 0..<2 {
            looks = 0
            while !display.isDisplayModeSwitchInProgress, looks < 10 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                looks += 1
            }
            guard display.isDisplayModeSwitchInProgress else { break }
            let began = Date()
            looks = 0
            while display.isDisplayModeSwitchInProgress, looks < 200 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                looks += 1
            }
            took = (took ?? 0) + Date().timeIntervalSince(began)
        }
        // A moment more for the TV to show a picture again.
        if took != nil { try? await Task.sleep(nanoseconds: 300_000_000) }
        return took
    }
    #endif

    // MARK: A frozen film

    /// From the film's start to its close, a look every second (`lookForFreeze`).
    private func watchForFreeze(_ p: AVPlayer, _ play: PhonePlay) {
        freezeWatch?.cancel()
        freeze = Self.freshFreeze()
        checkStuck = false
        stoppedItself = false
        pausedBySomeone = false
        #if os(iOS)
        unexplainedStopAt = nil
        #endif
        stopsNoted = 0
        idleStalls = 0
        reopenPlace = nil
        broughtBefore = 0
        farBefore = 0
        farBase = nil
        farLookedAt = nil
        lastPlace = play.start > 5 ? play.start : 0
        failedWords = nil
        owedToOwnPlayer = false
        handingOver = false
        freezeWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.player === p else { return }
                self.lookForFreeze(p, play)
            }
        }
    }

    /// One look at a film that has started (`FilmFreeze` decides).
    ///
    /// - Seen reading from two places far apart: to the app's own player before it stops, not after (looked for here
    ///   and not from the player's own clock, which doesn't tick while a film stands still).
    /// - A film that should be playing, standing still with its next part in hand, is told to play, unless it's
    ///   waiting on a connection slower than itself.
    /// - One with nothing moving and nothing more of it arriving for twenty seconds, or whose item has failed, goes
    ///   on in the app's own player; where that can't be, it's opened again where it is, and after three of those
    ///   it's said why.
    ///
    /// Not a film someone paused, one whose sound the system has taken (it plays again when the sound comes back:
    /// `interrupted`), one at its end, one playing on another screen, or one with the app put away (unless it's in
    /// picture in picture, which plays on there).
    private func lookForFreeze(_ p: AVPlayer, _ play: PhonePlay) {
        guard begun, let item = p.currentItem else { return }
        // Why it couldn't play, kept while something was up over the player: said now that nothing is.
        if let words = pendingFailure, let c = controller, c.presentingViewController != nil, c.presentedViewController == nil,
           !inPictureInPicture {
            pendingFailure = nil
            failed(words)
            return
        }
        if checkStuck, p.rate != 0 || !stoppedItself {
            p.pause()
            stoppedItself = true
        }
        let broken = item.status == .failed
        let open = item.status == .readyToPlay
        let at = p.currentTime().seconds
        // Where it is: the player's word once the item is open and has found its place; until then where it's being
        // opened again, or where it last was (a new item says 0:00 before it's there, and opened again from that the
        // film started over).
        let found = open && reopenPlace == nil && at.isFinite
        let position = found ? at : (reopenPlace ?? lastPlace)
        if found, at > 0 { lastPlace = at }
        if found { lastOpened = item }
        // (Requests from two places far apart count from when this item first moves: `farNow`.)
        if farBase == nil, found, let before = farLookedAt, at > before, at - before < 5 { farBase = stream?.farAsksNow() ?? 0 }
        farLookedAt = found ? at : nil
        let length = item.duration.seconds
        let over = open && length.isFinite && length > 0 && position >= length - 1
        let onScreen = (UIApplication.shared.applicationState == .active || inPictureInPicture)
            && controller?.presentedViewController == nil
        // Meant to be moving: an open film that isn't paused, or that its player stopped by itself; one being opened
        // again unless someone has paused it meanwhile; one whose item has failed, paused or not (it's put right
        // where it stands, and stays paused if it was).
        let moving = broken || (open ? p.timeControlStatus != .paused || stoppedItself : !pausedBySomeone)
        // (One playing on another screen is left alone unless its item has failed: that one is opened again here, in
        // this player, so it stays on that screen; nothing else said or did anything about it.)
        let wants = onScreen && !over && !pausedBySystem && (broken || !p.isExternalPlaybackActive) && moving
        let keepPaused = broken && pausedBySomeone
        if wants, !broken, toOwnPlayer(play, at: position, asks: 60, why: "seen as it played") { return }
        // How far the player holds the film from where it is.
        var loaded = position
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let from = range.start.seconds, to = range.end.seconds
            if from.isFinite, to.isFinite, from <= position + 1, to > loaded { loaded = to }
        }
        let now = FilmFreeze.Look(at: ProcessInfo.processInfo.systemUptime, position: position, loaded: loaded,
                                  bytes: broughtBefore + (stream?.broughtNow() ?? 0), wantsToPlay: wants, failed: broken)
        let place = PhonePlayback.clock(position)
        switch freeze.look(now) {
        case .none:
            // Standing still a while, whatever it has in hand: fewer requests made from two places are enough.
            if freeze.still >= freeze.nudgeAfter, !broken { _ = toOwnPlayer(play, at: position, asks: 20, why: "standing still") }
        case .nudge:
            if toOwnPlayer(play, at: position, asks: 20, why: "standing still") { return }
            // Waiting until it has enough of the film to play without stopping, and it hasn't: left to (told to play
            // on a connection slower than the film, it played in bursts of a second or two).
            if p.reasonForWaitingToPlay == .toMinimizeStalls, !item.isPlaybackLikelyToKeepUp, !item.isPlaybackBufferFull { break }
            if checkStuck { break }
            Diagnostics.shared.notePlayback("\(play.title): still at \(place) with its next part in hand (\(Self.standing(p))): told to play")
            p.playImmediately(atRate: p.defaultRate > 0 ? p.defaultRate : 1)
        case .reopen:
            // The app's own player has it, rather than Apple's again (which opens it again only when that one can't).
            let how = broken ? "couldn’t go on" : "frozen, \(Self.standing(p))"
            if !keepPaused, toOwnPlayer(play, at: position, asks: nil, why: how) { return }
            let head = "\(play.title): \(broken ? "couldn’t go on" : "frozen") at \(place) (\(Self.standing(p)); the player said \(PhonePlayback.errorTrail(item)))"
            let tail = "; opened again there (time \(freeze.reopens))"
            // What the stream was waiting for, asked before it's let go.
            if let s = stream {
                s.waiting { words in Diagnostics.shared.notePlayback(head + ": " + words + tail) }
            } else {
                Diagnostics.shared.notePlayback(head + ", from a download or the TV" + tail)
            }
            reopen(p, play, at: position, playing: !keepPaused)
        case .giveUp:
            Diagnostics.shared.notePlayback("\(play.title): \(broken ? "couldn’t go on" : "frozen") at \(place) after being opened again \(freeze.reopens) times (\(Self.standing(p)))")
            let heard = stream?.recentFailure
            failed(stream?.refusalNow() ?? heard.map { PhonePlayback.failure($0, play) } ?? (broken ? failedWords : nil) ?? PhonePlayback.frozen)
        }
    }

    /// How the player stands, for the Macs' log: playing, stopped by itself, or waiting and what for.
    private static func standing(_ p: AVPlayer) -> String {
        switch p.timeControlStatus {
        case .playing: return "playing"
        case .paused: return "stopped by the player"
        default: return "waiting: " + (p.reasonForWaitingToPlay?.rawValue ?? "no reason given")
        }
    }

    /// Opens the film again at [seconds], [playing] (or paused there, for one someone had paused), in the player
    /// that's up: a new item, and for a film from Google a new stream, so whatever the old ones were stuck on goes
    /// with them. One that can't be opened is opened again in its turn (`lookForFreeze`), and why is said after the
    /// last of those.
    private func reopen(_ p: AVPlayer, _ play: PhonePlay, at seconds: Double, playing: Bool = true) {
        // A player that has failed itself (the system's sound and video services reset under it) plays no item again:
        // the film starts again in a new one, at its place. (Opened again in the same one, it failed five times, and a
        // download was said to be a copy that couldn't be played.)
        if p.status == .failed {
            var on = play
            on.start = seconds.isFinite && seconds > 0 ? seconds : play.start
            Diagnostics.shared.notePlayback("\(play.title): Apple’s player itself failed (\(PlayCrumb.trail(p.error))): started again in a new one")
            // As it was: paused if someone had paused it (media services reset while an iPad slept with a film paused:
            // started as a new Play, it played by itself with nobody there), with the very sound track and subtitles of
            // the last item that opened and had found its place (it came back on the file's first sound track, often
            // one Apple's player can't play, with no subtitles), and at its speed.
            let from = p.currentItem?.status == .readyToPlay && reopenPlace == nil ? p.currentItem : lastOpened
            let speed = Double(p.rate > 0 ? p.rate : p.defaultRate)
            present(on, chosen: speed > 0 && speed != 1 ? PhonePlayback.Choices(speed: speed) : nil, paused: !playing, carrying: from)
            return
        }
        // (The last one that opened and had found its place: one that never did has nothing chosen on it, and may
        // never answer; one still finding its place hasn't been given what was chosen yet.)
        let old = p.currentItem?.status == .readyToPlay && reopenPlace == nil ? p.currentItem : lastOpened
        let next: AVPlayerItem
        switch play.source {
        case .url(let u):
            next = AVPlayerItem(url: u)
        case .drive(let id):
            broughtBefore += stream?.broughtNow() ?? 0
            farBefore = farNow()
            farBase = nil
            farLookedAt = nil
            let s = DriveStream(fileID: id, name: play.title)
            stream = s
            next = AVPlayerItem(asset: s.asset())
            // (Memory still short after a warning: the new stream keeps as little as the old one was told to.)
            if roomBack != nil { s.shrink() }
        }
        next.externalMetadata = metadata
        // A minute ahead, or a quarter of one while memory is short (`memoryShort`).
        if roomBack != nil { next.preferredForwardBufferDuration = 15 } else { PhonePlayback.playing(next) }
        let place = seconds.isFinite ? max(0, seconds) : 0
        let on = PhonePlay(source: play.source, key: play.key, title: play.title, start: place, art: play.art, copyOf: play.copyOf)
        reopenPlace = place
        stoppedItself = false
        failedWords = nil
        watchStalls(next, p, play)
        watch(next, p, play)
        p.replaceCurrentItem(with: next)
        PhonePlayback.seekAhead(p, on)
        if playing { PhonePlayback.startPlaying(p) }
        Task { @MainActor [weak self] in
            // Once it's open, however long that takes: at that place, if the early ask didn't take (it would play on
            // from the beginning). Until then the film is where it's being opened (`reopenPlace`).
            while next.status == .unknown {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let now = self, now.player === p, p.currentItem === next else { return }
            }
            guard let self, self.player === p, p.currentItem === next, next.status == .readyToPlay else { return }
            await PhonePlayback.toResumePoint(p, on)
            guard self.player === p, p.currentItem === next else { return }
            // The sound and the subtitles chosen in the player, as they were (a new item starts with its own): given
            // two seconds before the film counts as back at its place, so whoever asks this item what was chosen
            // (the next time it's opened again, or handed over) is told what was, not what the file starts with.
            if let old {
                let carried = Task { await PhonePlayback.carryChoices(from: old, to: next) }
                await PhonePlayback.wait(for: carried, atMost: 2)
                guard self.player === p, p.currentItem === next else { return }
            }
            // A paused film opened again where its place was kept stands at the keyframe nearest it, up to two
            // seconds off: that's the same place, not a move. (Kept as one, it was stamped as the family's newest
            // as the film was closed or put away, over wherever a TV had got to since.)
            if !playing, let kept = self.reported, abs(kept - place) < 0.5 {
                let landed = p.currentTime().seconds
                if landed.isFinite { self.reported = landed }
            }
            if self.reopenPlace == place { self.reopenPlace = nil }
        }
    }

    /// Shows the player once the screen it goes over is still: the title's page that asked has closed (presenting
    /// while it's closing does nothing, and the film would never show).
    private func show(_ c: PlayerController, tries: Int) {
        guard controller === c, c.presentingViewController == nil else { return }
        let top = Self.top()
        let busy = top.map { $0.transitionCoordinator != nil || $0.presentedViewController != nil || $0.isBeingPresented || $0.isBeingDismissed } ?? true
        // The first look is a moment later, so a page closing after Play has begun to close.
        if tries == 0 || (busy && tries < 40) {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: tries == 0 ? 120_000_000 : 50_000_000)
                self?.show(c, tries: tries + 1)
            }
            return
        }
        guard let top else {
            // Nowhere to show it: play anyway, as before.
            onScreen = true
            if fileReady, let p = player, let play = current { ready(p, play) }
            return
        }
        presentAttempts += 1
        let attempt = presentAttempts
        // UIKit refuses a presentation silently (the screen under it still changing): looked at a second later, and
        // put up again over whatever is on top then (a few times at most).
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.controller === c, c.presentingViewController == nil, !self.inPictureInPicture,
                  self.presentAttempts == attempt, attempt < 4 else { return }
            self.show(c, tries: 40)
        }
        top.present(c, animated: true) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.controller === c else { return }
                self.onScreen = true
                if self.fileReady, let p = self.player, let play = self.current { self.ready(p, play) }
                if let offer = self.pendingOffer {
                    self.pendingOffer = nil
                    self.offerCopy(offer.play, id: offer.id, words: offer.words)
                }
                guard let words = self.pendingFailure else { return }
                self.pendingFailure = nil
                self.failed(words)
            }
        }
    }

    /// The title's picture behind the player's spinner until the first frame shows, and beside its name in the
    /// player's info and in Now Playing.
    private func poster(_ url: URL, on c: PlayerController, play: PhonePlay) {
        c.loadViewIfNeeded()
        guard let overlay = c.contentOverlayView else { return }
        let v = UIImageView(frame: overlay.bounds)
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        v.contentMode = .scaleAspectFill
        v.clipsToBounds = true
        v.alpha = 0.6
        overlay.addSubview(v)
        if let img = ImageStore.shared.cached(url) {
            v.image = img
            artwork(img, for: play)
        } else {
            Task { @MainActor [weak v, weak self] in
                let img = await ImageStore.shared.image(url)
                v?.image = img
                if let img { self?.artwork(img, for: play) }
            }
        }
        displayWatch = c.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak v, weak c] _, _ in
            Task { @MainActor [weak v, weak c] in
                guard let v, let c, c.isReadyForDisplay else { return }
                UIView.animate(withDuration: 0.25, animations: { v.alpha = 0 }, completion: { _ in v.removeFromSuperview() })
            }
        }
    }

    /// The title's picture with its name in the player's metadata, on the item playing and any that takes over.
    private func artwork(_ image: UIImage, for play: PhonePlay) {
        Task { @MainActor [weak self] in
            let data = await Task.detached(priority: .utility) { image.jpegData(compressionQuality: 0.85) }.value
            guard let self, let data, self.current?.id == play.id else { return }
            let a = AVMutableMetadataItem()
            a.identifier = .commonIdentifierArtwork
            a.value = data as NSData
            a.dataType = kCMMetadataBaseDataType_JPEG as String
            a.extendedLanguageTag = "und"
            #if os(tvOS)
            // Apple TV: beside what the info panel says about the film in words (`describe`).
            self.artItem = a
            self.metadata = self.infoItems + [a]
            #else
            self.metadata = [Self.titleItem(play.title), a]
            #endif
            self.item?.externalMetadata = self.metadata
        }
    }

    /// Google refused the film with its daily limit: the copy made earlier is played, or one is offered, unless
    /// Google is refusing the other films too (then a copy wouldn't play either, and that is what's said).
    private func overLimit(_ play: PhonePlay, id: String, words: String) {
        Task { @MainActor [weak self] in
            let answer = await PhonePlayback.limitAnswer(for: id)
            guard let self, self.current?.id == play.id else { return }
            switch answer {
            case .said(let said): self.failed(said)
            case .copy(let copy): self.present(play.playing(copy: copy, of: id))
            case .offerCopy(let words): self.offerCopy(play, id: id, words: words)
            }
        }
    }

    /// Offers to make a copy of the film in Google Drive and play that.
    private func offerCopy(_ play: PhonePlay, id: String, words: String?, landedNow: Bool = false) {
        guard let c = controller, current?.id == play.id else { return }
        // Not on screen yet: offered as soon as it is.
        guard c.presentingViewController != nil else { pendingOffer = (play, id, words); return }
        #if os(iOS)
        // Still on its way up: offered once it has landed (an offer put up over a screen still coming up is refused
        // without a word, as `failed`'s note is).
        if !landedNow, comingUp(c) {
            Task { @MainActor [weak self, weak c] in
                await self?.landed(c)
                guard let self, let c, self.controller === c, self.current?.id == play.id else { return }
                self.offerCopy(play, id: id, words: words, landedNow: true)
            }
            return
        }
        #endif
        guard c.presentedViewController == nil else { return }
        let alert = UIAlertController(title: PhonePlayback.limitTitle, message: words ?? PhonePlayback.copyOffer, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Play a Copy", style: .default) { [weak self] _ in self?.makeCopy(play, id: id) })
        alert.addAction(UIAlertAction(title: "Not Now", style: .cancel) { [weak c] _ in c?.dismiss(animated: true) })
        c.present(alert, animated: true)
    }

    /// Has Google make the copy (it can take a minute for a big film), then plays it.
    private func makeCopy(_ play: PhonePlay, id: String) {
        guard let c = controller, current?.id == play.id else { return }
        let wait = UIAlertController(title: PhonePlayback.makingCopy, message: nil, preferredStyle: .alert)
        c.present(wait, animated: true)
        let shown = Date()
        Task { @MainActor [weak self] in
            let made: Result<String, Error>
            do { made = .success(try await GoogleDrive.makeCopy(of: id)) } catch { made = .failure(error) }
            // The note comes down first, whatever follows: not before it has finished coming up (taking it down
            // mid-way doesn't take), and a moment is given for it to go.
            let up = Date().timeIntervalSince(shown)
            if up < 0.8 { try? await Task.sleep(nanoseconds: UInt64((0.8 - up) * 1_000_000_000)) }
            wait.dismiss(animated: false)
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard let self, self.current?.id == play.id else { return }
            switch made {
            case .success(let copy):
                Diagnostics.shared.notePlayback("\(play.title): a copy made in Google Drive, played instead")
                self.present(play.playing(copy: copy, of: id))
            case .failure(let error):
                self.failed((error as? GoogleDrive.Failure)?.message ?? error.localizedDescription)
            }
        }
    }

    /// Says why it can't play, over the player; OK closes the player. What was playing stops first, where it got to
    /// kept: left as it was, a film slow to start began playing under "It didn't start within 30 seconds" (and one
    /// opened again under "It stopped and couldn't be started again"), whose only button closes it.
    private func failed(_ words: String, again: Int = 0, landedNow: Bool = false) {
        guard let c = controller else { return }
        report()
        startAnyway?.cancel()
        startAnyway = nil
        statusWatch?.invalidate()
        statusWatch = nil
        player?.replaceCurrentItem(with: nil)
        // Not on screen yet: said as soon as it is.
        guard c.presentingViewController != nil else { pendingFailure = words; return }
        #if os(iOS)
        // Still on its way up: said once it has landed. UIKit refuses a note put up over a screen that's still coming
        // up, without a word: a film that failed in that half second (one Google refused at once, one handed here by
        // the app's own player that couldn't be opened here either) left the player up with nothing in it, its Play
        // button doing nothing and nothing said, for good.
        if !landedNow, comingUp(c) {
            guard pendingFailure == nil else { return }
            pendingFailure = words
            Task { @MainActor [weak self, weak c] in
                await self?.landed(c)
                // (Said meanwhile as the player landed, `show`: then there's nothing left to say.)
                guard let self, let c, self.controller === c, let w = self.pendingFailure else { return }
                self.pendingFailure = nil
                self.failed(w, again: again, landedNow: true)
            }
            return
        }
        #endif
        guard c.presentedViewController == nil else {
            // Something of the player's own is up over it (AirPlay's list, say): said once that has gone, rather
            // than never. (Not a second failure behind one of these notes: that one is enough.)
            guard !(c.presentedViewController is UIAlertController), pendingFailure == nil else { return }
            pendingFailure = words
            Task { @MainActor [weak self, weak c] in
                while let c, self?.controller === c, c.presentedViewController != nil {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                guard let self, let c, self.controller === c, let w = self.pendingFailure else { return }
                self.pendingFailure = nil
                self.failed(w)
            }
            return
        }
        let alert = UIAlertController(title: "Can’t Play This Here", message: words, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak c] _ in c?.dismiss(animated: true) })
        c.present(alert, animated: true)
        #if os(iOS)
        // Looked at a moment later: a note UIKit refused all the same is put up again (a few times at most), rather
        // than the player left up with nothing in it and nothing said.
        guard again < 3 else { return }
        Task { @MainActor [weak self, weak c, weak alert] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, let c, self.controller === c, c.presentingViewController != nil, !c.isBeingDismissed,
                  c.presentedViewController == nil, alert?.presentingViewController == nil else { return }
            self.failed(words, again: again + 1)
        }
        #endif
    }

    #if os(iOS)
    /// Whether the player is still on its way up: nothing can be put up over it until it has landed.
    private func comingUp(_ c: UIViewController) -> Bool {
        c.isBeingPresented || c.transitionCoordinator != nil
    }

    /// Waits for the player to land (three seconds at most: nothing waits on a screen that never says it has).
    private func landed(_ c: UIViewController?) async {
        for _ in 0..<30 {
            guard let c, comingUp(c) else { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    #endif

    /// The screen to show it over: the topmost one. (A camera asked for by a tapped alert goes over it too:
    /// `CameraRequest`.)
    static func top() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController ?? scene?.windows.first?.rootViewController
        while let next = vc?.presentedViewController, !next.isBeingDismissed { vc = next }
        return vc
    }

    /// The app is put away with a film open here (the film stays open under the app, which the system then
    /// suspends; in picture in picture it plays on): where it got to is kept and shared with the family's other
    /// devices now. Nothing was shared at that moment, and a TV went on with the film from minutes back.
    private func putAway() {
        guard player != nil, begun else { return }
        report()
        PhonePlayback.shareAsPutAway()
    }

    /// Where the film showing here has got to is kept now (`PhonePlayback.keepPlaces`).
    func keepPlace() {
        report()
    }

    /// Where it got to, once it has started (one that never started would only stamp its old place as the newest,
    /// over a TV's newer one).
    private func report() {
        // Only once it has played: a film that never started (it failed to open) leaves where it was left off alone.
        // Not while it's being opened again either: the new item says 0:00 until it has found its place.
        guard begun, reopenPlace == nil, let p = player, let play = current, !PhonePlayback.holdsPlace(play) else { return }
        let pos = p.currentTime().seconds, dur = p.currentItem?.duration.seconds ?? 0
        guard pos.isFinite, pos > 0 else { return }
        // And only once it has moved from where it was started: opened and closed again, a film stamped the place
        // this device had for it (which another device may have moved on from) as the family's newest.
        if !leftStart {
            guard abs(pos - play.start) >= 3 else { return }
            leftStart = true
        }
        // Not the place it has already kept: a film left paused here, kept again each time the app was put away
        // (`putAway`) or as it was closed, stamped its old place as the family's newest, over wherever a TV had got
        // to with it since.
        if let reported, abs(pos - reported) < 0.5 { return }
        reported = pos
        DriveLibrary.shared.played(play.key, title: play.title, pos: pos * 1000, dur: dur.isFinite ? dur * 1000 : 0)
    }

    /// Another device had got to [seconds] in the film just started here (`PhonePlayback.catchUp`): moved there, if
    /// it's this film and still where it was started.
    func catchUp(_ play: PhonePlay, to seconds: Double) -> PhonePlayback.CaughtUp {
        guard let p = player, current?.id == play.id else { return .no }
        // (Not begun, or an item just opened again still finding its place: asked again in a moment.)
        guard begun, reopenPlace == nil else { return .opening }
        if let not = PhonePlayback.awayFromStart(play, now: p.currentTime().seconds, placed: placedAtStart) { return not }
        p.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: PhonePlayback.nearEnough, toleranceAfter: PhonePlayback.nearEnough)
        lastPlace = seconds
        return .moved
    }

    #if os(tvOS)
    /// Apple's player hopping between this film's sound and its picture (`TVHandOff`): the film is remembered as one
    /// for the TV's own player, and goes on there from where it is, when the TV this Apple TV is plugged into has
    /// been chosen and is on. Looked at once for each film played.
    private func handOffIfHopping() {
        guard begun, !handedOff, let play = current, let p = player, stream?.hoppingNow() == true,
              play.key.hasPrefix("drive:") else { return }
        handedOff = true
        TVHandOff.remember(play.key)
        // The app's own player reads such a film its own way, each track straight on: the film goes on there, from
        // where it is. (Only when it couldn't open the film does the TV's own player get it, below.)
        if !OwnPlayer.hasGivenUp(on: play.key) {
            let at = p.currentTime().seconds
            var on = play
            if at.isFinite, at > 0 { on.start = at }
            Diagnostics.shared.notePlayback("\(play.title): Apple’s player is hopping between its sound and picture; it goes on in the app’s own player")
            // Once this look at the film is over (it's made from inside Apple's player's own clock).
            Task { @MainActor in OwnPlayer.start(on) }
            return
        }
        let fleet = Fleet.shared
        guard let screen = TVHandOff.screen(fleet) else {
            Diagnostics.shared.notePlayback("\(play.title): Apple’s player is hopping between its sound and picture; no TV to hand it to")
            if !TVHandOff.chosen {
                fleet.alert("This Film Stutters Here", "Its sound and picture are stored far apart, which Apple’s player handles badly. In Settings, Watch, choose the TV this Apple TV is plugged into, and films like it play on that TV’s own player.")
            }
            return
        }
        let at = p.currentTime().seconds
        let action = PlayAction(key: play.key, title: play.title, position: at.isFinite && at > 0 ? at * 1000 : nil,
                                label: nil, duration: nil, resume: nil, latest: nil)
        Diagnostics.shared.notePlayback("\(play.title): Apple’s player is hopping between its sound and picture; handed to \(screen.name)")
        controller?.dismiss(animated: true)
        PlayRouter.start(action, fleet: fleet, on: screen)
        fleet.alert("Playing on \(screen.name)", "Apple’s player stutters on this film, so it’s playing on the TV’s own player. It starts there from now on.")
    }
    #endif

    /// The player went away: closed, or (in picture in picture) its window closed.
    private func closed() {
        guard !inPictureInPicture else { return }
        finish()
        Self.letSoundGo()
    }

    /// Where the film's sound is switched on and off, one after the other: a film started just after another closed
    /// is always switched on after that one was switched off.
    private static let soundQueue = DispatchQueue(label: "woodruff.film-sound", qos: .userInitiated)

    /// The film has closed (by someone, or in its small window): its sound is switched off, and the app whose sound
    /// it stopped (a podcast, music) is told it may play again. Left on, that sound stayed stopped until it was
    /// started by hand. Not while another film has opened meanwhile (its note, `PlayCrumb`, is there) or a camera's
    /// sound plays. (The app's own player's close on the iPhone does the same: `PhoneOwnPlayer.present`.)
    static func letSoundGo() {
        soundQueue.async {
            guard UserDefaults.standard.object(forKey: "playing.crumb") == nil else { return }
            #if os(iOS)
            guard !CameraSound.shared.speaking else { return }
            #endif
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// [handedOn]: the film goes on in another player here (handed over, or started again in a new one).
    private func finish(handedOn: Bool = false) {
        guard player != nil else { return }
        report()
        if let p = player, let play = current, begun { notePlayback(p, play) }
        // Watch shows where it was left off at once.
        DriveLibrary.shared.playStopped(handedOn: handedOn)
        if UIApplication.shared.applicationState == .active {
            // Queued, not waited for: the page the player closes back to froze while the whole library was written
            // (the app leaving still waits for it).
            DriveLibrary.shared.flush(wait: false)
            Task { await DriveLibrary.shared.sync() }
        } else {
            // Closed with the app away or going (picture in picture's own close button over another app, or picture
            // in picture failing to start as the app was put away): shared with the system holding the app open until
            // that's done, as when it's put away. Left to a plain sync, the app was suspended part-way through it, and
            // a TV went on with the film from up to ten minutes back.
            PhonePlayback.shareAsPutAway()
        }
        if let t = ticker { player?.removeTimeObserver(t) }
        ticker = nil
        if let w = stallWatch { NotificationCenter.default.removeObserver(w) }
        stallWatch = nil
        if let w = rateWatch { NotificationCenter.default.removeObserver(w) }
        rateWatch = nil
        pausedBySystem = false
        roomBack?.cancel()
        roomBack = nil
        freezeWatch?.cancel()
        freezeWatch = nil
        stoppedItself = false
        pausedBySomeone = false
        reopenPlace = nil
        failedWords = nil
        owedToOwnPlayer = false
        handingOver = false
        if let w = gaveUpWatch { NotificationCenter.default.removeObserver(w) }
        gaveUpWatch = nil
        statusWatch?.invalidate()
        statusWatch = nil
        displayWatch?.invalidate()
        displayWatch = nil
        watchdog?.cancel()
        watchdog = nil
        startAnyway?.cancel()
        startAnyway = nil
        pendingFailure = nil
        pendingOffer = nil
        startPaused = false
        carriedFrom = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        stream = nil
        item = nil
        metadata = []
        #if os(tvOS)
        infoItems = []
        artItem = nil
        nextUp = nil
        offeringNext = false
        #endif
        switchWait = nil
        current = nil
        controller = nil
        PlayCrumb.clear()
    }

    // MARK: Picture in picture

    nonisolated func playerViewControllerWillStartPictureInPicture(_ c: AVPlayerViewController) {
        MainActor.assumeIsolated { if c === controller { inPictureInPicture = true } }
    }

    nonisolated func playerViewControllerDidStopPictureInPicture(_ c: AVPlayerViewController) {
        MainActor.assumeIsolated {
            guard c === controller else { return }
            inPictureInPicture = false
            // Closed from its small window (not brought back full screen): done.
            if controller?.presentingViewController == nil {
                finish()
                Self.letSoundGo()
                return
            }
            // Back on the screen, and the app's own player's film since it went small: over to it, once the player
            // has finished coming back.
            guard owedToOwnPlayer, let p = player else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 700_000_000)
                // (Not one someone paused in its small window: the app's own player would start it playing. It goes
                // over at the next look once it plays again and is seen reading from two places, or freezes.)
                guard let self, self.player === p, self.owedToOwnPlayer, !self.inPictureInPicture, !self.pausedBySomeone,
                      let play = self.current, self.controller?.presentingViewController != nil else { return }
                self.owedToOwnPlayer = false
                let at = p.currentTime().seconds
                _ = self.toOwnPlayer(play, at: at.isFinite && at > 0 ? at : self.lastPlace, asks: nil, why: "back from picture in picture")
            }
        }
    }

    /// Picture in picture couldn't start after all: the film isn't in it. With the player not on screen either (it
    /// left as picture in picture began), the film is closed as it would have been, its place kept. (Marked as in
    /// picture in picture still, closing it later kept nothing and the film's note stayed fresh.)
    nonisolated func playerViewController(_ c: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated {
            guard c === controller else { return }
            inPictureInPicture = false
            if controller?.presentingViewController == nil {
                finish()
                Self.letSoundGo()
            }
        }
    }

    /// Picture in picture leaves the full-screen player (so other apps can be used).
    nonisolated func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ c: AVPlayerViewController) -> Bool { true }

    /// Brought back from picture in picture: full screen again.
    nonisolated func playerViewController(_ c: AVPlayerViewController,
                                          restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            guard let controller, controller.presentingViewController == nil, let top = Self.top() else { done(true); return }
            // Told once: when it's up, or two seconds on if UIKit never says (a presentation it refused never calls
            // back, and the system waited on it for good).
            var told = false
            let tell: (Bool) -> Void = { up in
                guard !told else { return }
                told = true
                done(up)
            }
            top.present(controller, animated: true) { [weak self] in
                tell(true)
                MainActor.assumeIsolated {
                    // What went wrong while it was small, said now that it's full screen again.
                    guard let self, self.controller === controller, let words = self.pendingFailure else { return }
                    self.pendingFailure = nil
                    self.failed(words)
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                tell(false)
            }
        }
    }
}

/// Apple's player, telling when it has gone (its close button, or a swipe down).
final class PlayerController: AVPlayerViewController {
    var onGone: (() -> Void)?
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onGone?() }
    }
}
#endif

#if os(macOS)

/// Apple's Mac player (AVPlayerView, as in the TV app and QuickTime) in a window of its own: floating controls, full
/// screen, picture in picture. The window is dark whatever the Mac's appearance, opens where it was last left, and
/// its title bar goes while the film plays with the pointer at rest. Where the film's got to is saved every 10
/// seconds and when the window closes, for Continue Watching.
@MainActor
final class MacPlayer: NSObject, NSWindowDelegate, AVPlayerViewDelegate, AVPlayerViewPictureInPictureDelegate {
    static let shared = MacPlayer()
    /// The name the window's place and size are kept under, from one film to the next.
    private static let frameName = "WoodruffFilmWindow"
    private var window: NSWindow?
    /// Apple's own view of the film in that window (`giveWindow` asks whether it's still there), and whether it has
    /// said its picture is in full screen from its own button, or in picture in picture.
    private weak var appleView: AVPlayerView?
    private var appleFullScreen = false
    private var applePicture = false
    private var player: AVPlayer?
    /// Kept while a Drive video plays (it fetches the parts the player asks for).
    private var stream: DriveStream?
    private var ticker: Any?
    /// Asks, each second the film plays, whether the title bar can go (`rest`).
    private var resting: Any?
    /// When the pointer last moved over the film's window (or the film opened).
    private var pointerAt = Date()
    private var current: PhonePlay?
    private var watch: Task<Void, Never>?
    /// The film has played (its first frame moved): only then is where it got to kept. One that never started (it
    /// failed to open) would only stamp its old place as the newest, over a TV's newer one.
    private var begun = false
    /// Hears the film stop to wait for more of itself, and how many times it has (`PhonePlayback.noteStall`).
    private var stallWatch: NSObjectProtocol?
    private var stalls = 0
    /// Hears the system pause the film (written in the Macs' log with why).
    private var rateWatch: NSObjectProtocol?
    /// Hears an item give up before its end.
    private var gaveUpWatch: NSObjectProtocol?
    /// Hears the film play to its end.
    private var endWatch: NSObjectProtocol?
    /// Tells a film that has frozen from one that's waiting for more of itself (`FilmFreeze`), looked at once a
    /// second from the film's start to its close (`look`). Apple's player can stop for good with the film still up
    /// and nothing said, as it did on an iPad; on a Mac nothing would have noticed.
    private var freeze = FilmFreeze(reopensAtMost: MacPlayer.reopensAtMost)
    /// How many times a film is opened again before it's said why it can't go on (with the connection gone, about
    /// two minutes of trying).
    private static let reopensAtMost = 5
    /// The player stopped by itself (it couldn't go on): still a film that should be playing, not one someone paused.
    private var stoppedItself = false
    /// Someone paused the film: it stays paused whatever is done for it meanwhile.
    private var pausedBySomeone = false
    /// What the streams let go of when the film was opened again had brought, and had counted of requests made while
    /// the player read two places far apart (each new one counts from nothing).
    private var broughtBefore: Int64 = 0
    private var farBefore = 0
    /// The stream's count of those requests when the item now playing first moved (nil until it has), and where the
    /// film was at the look before this one (`farNow`).
    private var farBase: Int?
    private var farLookedAt: Double?
    /// Where the film last was while it was open: where it's opened again from when its player can't say.
    private var lastPlace: Double = 0
    /// The item that has just opened is being taken to its place (it says 0:00 until it's there).
    private var placing = false
    /// The film has moved from where it was started: only then is where it got to kept (`report`).
    private var leftStart = false
    /// The place last kept for this film (`report`): the same place isn't stamped again as the family's newest.
    private var reported: Double?
    /// The last item that had opened and been taken to its place: the one to ask what was chosen (`toOwnPlayer`)
    /// when the one in the player has failed, or is still on its way to its place.
    private var lastOpened: AVPlayerItem?
    /// The film is on its way to the app's own player: what was chosen here is being read first (`toOwnPlayer`).
    private var handingOver = false
    /// What was chosen in the app's own player for a film it handed back (`present`), taken up as the film starts.
    private var chosenElsewhere: PhonePlayback.Choices?
    /// The window closing is the film going on in the other player, or opened again (`closeForAnother`).
    private var goesOn = false
    /// When the film last stopped with no reason given, and the Mac's sleeping and waking (a stop that comes with
    /// either is the Mac's, and stays: `watchPauses`).
    private var unexplainedStopAt: Date?
    private var asleep = false
    private var sleptAt = Date.distantPast
    private var wokeAt = Date.distantPast
    private var sleepWatch: [NSObjectProtocol] = []
    /// Times the film has stopped to wait with nothing owed to it, on a connection well faster than the film.
    private var idleStalls = 0

    /// The film stopping: by the system or by its player (written in the Macs' log with why,
    /// `PhonePlayback.systemPause`), or paused by someone.
    private func watchPauses(_ p: AVPlayer, _ play: PhonePlay) {
        if let w = rateWatch { NotificationCenter.default.removeObserver(w) }
        rateWatch = NotificationCenter.default.addObserver(forName: AVPlayer.rateDidChangeNotification, object: p,
                                                           queue: .main) { [weak self] note in
            let reason = PhonePlayback.reason(note)
            MainActor.assumeIsolated {
                guard let self, self.player === p else { return }
                guard p.rate == 0 else {
                    self.stoppedItself = false
                    self.pausedBySomeone = false
                    return
                }
                let asked = reason == AVPlayer.RateDidChangeReason.setRateCalled
                // (Before its first frame, a stop that comes with the Mac going to sleep or waking is the Mac's, and
                // stays as one someone made: the film waits there, and isn't told on waking that it didn't start.)
                let when = Date()
                let macs = self.asleep || when.timeIntervalSince(self.sleptAt) < 5 || when.timeIntervalSince(self.wokeAt) < 10
                if asked || (!self.begun && macs) { self.pausedBySomeone = true }
                guard self.begun else { return }
                guard let why = PhonePlayback.systemPause(reason) else {
                    // Stopped part-way with no one asking and no reason the system names: the player's own doing,
                    // looked at as a film that should be playing (`look`). It was taken for one someone had paused
                    // and never looked at again. Not when the Mac is going to sleep or has just woken.
                    let length = p.currentItem?.duration.seconds ?? 0, at = p.currentTime().seconds
                    let atEnd = length.isFinite && length > 0 && at >= length - 1
                    guard !asked, !atEnd else { return }
                    let now = Date()
                    if self.asleep || now.timeIntervalSince(self.sleptAt) < 5 || now.timeIntervalSince(self.wokeAt) < 10 {
                        self.pausedBySomeone = true
                        return
                    }
                    self.stoppedItself = true
                    self.unexplainedStopAt = now
                    Diagnostics.shared.notePlayback("\(play.title): stopped at \(PhonePlayback.clock(at)) (\(reason?.rawValue ?? "no reason given"))")
                    return
                }
                // Stopped by the player, not by anyone: looked at as a film that should be playing (`look`).
                if reason == AVPlayer.RateDidChangeReason.setRateFailed { self.stoppedItself = true }
                Diagnostics.shared.notePlayback("\(play.title): paused at \(PhonePlayback.clock(p.currentTime().seconds)) by the system: \(why)")
            }
        }
        guard sleepWatch.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        sleepWatch.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.asleep = true
                self.sleptAt = Date()
                // The film stopped a moment before the Mac said it was going to sleep: that stop was the Mac's.
                if let at = self.unexplainedStopAt, Date().timeIntervalSince(at) < 5, self.stoppedItself {
                    self.stoppedItself = false
                    self.pausedBySomeone = true
                }
                // (So was the stop of one that hadn't shown its first frame yet: it waits there, as one someone
                // paused, and isn't told on waking that it didn't start.)
                if !self.begun, let p = self.player, p.rate == 0 { self.pausedBySomeone = true }
            }
        })
        sleepWatch.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.asleep = false
                self?.wokeAt = Date()
            }
        })
    }

    /// Hears [item] stop to wait for more of itself (written in the Macs' log with what the stream was waiting for),
    /// give up before the film's end (the player stops by itself then, its item still open), and play to its end.
    private func watchStalls(_ item: AVPlayerItem, _ p: AVPlayer, _ play: PhonePlay) {
        if let w = stallWatch { NotificationCenter.default.removeObserver(w) }
        stallWatch = NotificationCenter.default.addObserver(forName: Notification.Name.AVPlayerItemPlaybackStalled, object: item,
                                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player === p else { return }
                self.stalls += 1
                PhonePlayback.noteStall(play.title, at: p.currentTime().seconds, count: self.stalls, stream: self.stream)
                // Stopped to wait with everything it asked for already handed to it, on a connection twice as fast
                // as the film or more: it's Apple's player that can't keep this film going. The third such stop in
                // a viewing, the app's own player has it (as on an iPhone or iPad).
                guard self.begun, let s = self.stream, !s.owingNow(), s.recentFailure == nil,
                      let r = PhonePlayback.rates(s, p.currentItem), r.fastest >= r.needs * 2 else { return }
                self.idleStalls += 1
                if self.idleStalls >= 3 {
                    _ = self.toOwnPlayer(play, at: p.currentTime().seconds, asks: nil,
                                         why: "stopped to wait \(self.idleStalls) times with nothing owed to it")
                }
            }
        }
        if let w = gaveUpWatch { NotificationCenter.default.removeObserver(w) }
        gaveUpWatch = NotificationCenter.default.addObserver(forName: Notification.Name.AVPlayerItemFailedToPlayToEndTime, object: item,
                                                             queue: .main) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated {
                guard let self, self.player === p, self.begun else { return }
                self.stoppedItself = true
                Diagnostics.shared.notePlayback("\(play.title): the player gave up at \(PhonePlayback.clock(p.currentTime().seconds)), before the film’s end (\(PlayCrumb.trail(error)))")
            }
        }
        if let w = endWatch { NotificationCenter.default.removeObserver(w) }
        endWatch = NotificationCenter.default.addObserver(forName: Notification.Name.AVPlayerItemDidPlayToEndTime, object: item,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player === p, self.begun else { return }
                self.playedToEnd(p)
            }
        }
    }

    /// The film played to its end: its window closes, as the app's own player's does (it stayed on its last frame).
    /// Closed as by its own button: where it got to is kept (`letGo`), and a film that got to its end is marked
    /// watched by that.
    ///
    /// Not while Apple's picture is in a window of the system's instead (`giveWindow`), which could be left behind with
    /// nothing in it. From the player's own full screen the picture is asked back first; in picture in picture the
    /// small window stays, on the last frame, for whoever is watching to close. The film's window closes once the
    /// picture is back in it (and no alert over it waits for an answer), unless someone has gone back in the film or
    /// played it again meanwhile.
    private func playedToEnd(_ p: AVPlayer) {
        guard let item = p.currentItem else { return }
        guard pictureAway || window?.attachedSheet != nil else { window?.close(); return }
        if !applePicture, let full = appleView?.window, full !== window, full.styleMask.contains(.fullScreen),
           full.attachedSheet == nil {
            full.toggleFullScreen(nil)
        }
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.player === p, p.currentItem === item, p.rate == 0,
                      p.currentTime().seconds >= item.duration.seconds - 1 else { return }
                if self.pictureAway || self.window?.attachedSheet != nil { continue }
                self.window?.close()
                return
            }
        }
    }

    /// Apple's picture is in a window of the system's, not the film's own: in picture in picture, or in full screen
    /// from the player's own button.
    private var pictureAway: Bool {
        guard let w = window else { return false }
        return applePicture || appleView?.window !== w || (appleFullScreen && !w.styleMask.contains(.fullScreen))
    }

    /// Requests Apple's player has made from two places far apart while the film played. Not those an item makes as
    /// it opens: the file's index and the place the film starts from are far apart for any film resumed part-way,
    /// and an Apple TV made 22 such requests opening one item. Counted with those, a film opened again after the
    /// connection had dropped was taken for one read from two places, and kept for the app's own player from then
    /// on. So each item's requests count from when it first moves.
    private func farNow() -> Int {
        guard let base = farBase else { return farBefore }
        return farBefore + max(0, (stream?.farAsksNow() ?? 0) - base)
    }

    /// The film goes on in the app's own player (`MacOwnPlayer`), from [seconds] in, when Apple's player can't be
    /// trusted with it, and starts there from now on: it's reading the film from two places far apart at once
    /// ([asks] requests or more made while it did, over every stream this viewing has had), or ([asks] nil) it has
    /// frozen or failed with the stream sound. False (nothing done) for a film that isn't from Drive, for one the
    /// app's own player couldn't play a moment ago, and for one that stopped while the connection or Google was
    /// failing (opened again here instead).
    private func toOwnPlayer(_ play: PhonePlay, at seconds: Double, asks: Int?, why: String) -> Bool {
        guard case .drive = play.source, play.key.hasPrefix("drive:") else { return false }
        // (Not a film playing on another screen, AirPlay: the app's own player can't send its picture there.)
        guard player?.isExternalPlaybackActive != true else { return false }
        // (Already on its way there: what was chosen here is being read.)
        guard !handingOver else { return true }
        let far = farNow()
        let twoPlaces = far >= max(1, asks ?? 20)
        let sound = stream?.soundNow() == true
        guard twoPlaces || (asks == nil && sound), !MacOwnPlayer.hasGivenUp(on: play.key) else { return false }
        MacOwnPlayer.remember(play.key)
        var on = play
        on.start = seconds.isFinite && seconds > 0 ? seconds : play.start
        let what = twoPlaces ? "is reading it from two places at once" : "has stopped"
        Diagnostics.shared.notePlayback("\(play.title): Apple’s player \(what) (\(why) at \(PhonePlayback.clock(on.start))); it goes on in the app’s own player, and starts there from now on; the stream: \(stream?.askedNow() ?? "none")")
        // Once this look at the film is over, with the sound, the subtitles and the speed chosen here, as far as the
        // film has them there (it went over with the file's first sound track, no subtitles and its own speed).
        // (From the last item what was chosen had reached: one just opened again starts with the file's own sound and
        // no subtitles until they've been carried to it, and one that has failed may never say.)
        handingOver = true
        let now = player?.currentItem
        let item = now?.status == .readyToPlay && !placing ? now : (lastOpened ?? now), from = player
        let speed = player.map { Double($0.rate > 0 ? $0.rate : $0.defaultRate) } ?? 1
        Task { @MainActor [weak self] in
            let chosen = await PhonePlayback.choices(of: item, speed: speed > 0 ? speed : 1)
            // (Closed by someone, or another film started, in that moment: nothing to hand over.)
            guard let self, self.player === from, self.current?.id == play.id else { return }
            MacOwnPlayer.handOver(on, chosen)
        }
        return true
    }

    /// The window of the film showing here, for the player that goes on with the same viewing in it ([play]'s, as
    /// handed on from one player to the other: `present`). Everything held for the film is let go of as when its
    /// window closes (`letGo`), but the window stays up as it is: where it was, as big, in full screen if it was, in
    /// front or behind. Nil, and nothing done, when this player isn't showing that viewing, or has an alert up over
    /// it (that one closes with its window, as before).
    ///
    /// Nor when Apple's picture isn't in the window to be swapped there: in picture in picture the window sits in
    /// the Dock and the picture in a small window of the system's, and from the player's own full-screen button the
    /// picture may be in a window of the system's too. Taken over then, the film would play on with its sound and
    /// nothing on screen. Those close, and the film opens in a window in front, as before. (The view says when it's
    /// in either; the window in the Dock, or the view gone from it, is refused whatever it has said.)
    func giveWindow(for play: PhonePlay) -> NSWindow? {
        guard let w = window, current?.id == play.id, w.attachedSheet == nil, !w.isMiniaturized, appleView?.window === w,
              !applePicture, !(appleFullScreen && !w.styleMask.contains(.fullScreen)) else { return nil }
        // (No longer this player's to hear about: whatever becomes of it from here isn't taken for this film's end.)
        w.delegate = nil
        letGo(keepingWindow: true)
        return w
    }

    // Apple's view, on where its picture is (`giveWindow`). Each only notes it for the view now in the window.
    nonisolated func playerViewWillEnterFullScreen(_ v: AVPlayerView) {
        MainActor.assumeIsolated { if v === appleView { appleFullScreen = true } }
    }
    nonisolated func playerViewDidExitFullScreen(_ v: AVPlayerView) {
        MainActor.assumeIsolated { if v === appleView { appleFullScreen = false } }
    }
    nonisolated func playerViewWillStartPicture(inPicture v: AVPlayerView) {
        MainActor.assumeIsolated { if v === appleView { applePicture = true } }
    }
    nonisolated func playerViewDidStopPicture(inPicture v: AVPlayerView) {
        MainActor.assumeIsolated { if v === appleView { applePicture = false } }
    }
    nonisolated func playerView(_ v: AVPlayerView, failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated { if v === appleView { applePicture = false } }
    }

    /// Closes the film showing here, without a word (the app's own player takes over). [next]: what's shown instead;
    /// the same film goes on there (handed over, or opened again), so it hasn't stopped (`letGo`).
    func closeForAnother(for next: PhonePlay? = nil) {
        // (An alert up over the film goes with its window, or with the system's full-screen one it was put over.)
        for host in [window, appleView?.window] {
            if let host, let sheet = host.attachedSheet { host.endSheet(sheet) }
        }
        // (Its window says it's closing as it's told to close: `windowWillClose`, `letGo`.)
        goesOn = next != nil && next?.key == current?.key
        window?.close()
        goesOn = false
    }

    /// One look at a film that has started, and what to do about it (`FilmFreeze`): nothing, tell it to play (its
    /// next part is in hand and it stands still), open it again where it is (nothing has moved or arrived for
    /// twenty seconds, or its item has failed), or say why it can't go on. Not a film someone paused, one at its end
    /// or one playing on another screen. [opened]: the item is open and has been taken to its place.
    private func look(_ p: AVPlayer, _ item: AVPlayerItem, opened: Bool) -> (step: FilmFreeze.Step, at: Double, wants: Bool) {
        let broken = item.status == .failed
        let at = p.currentTime().seconds
        let found = opened && !broken && !placing && at.isFinite
        let position = found ? at : lastPlace
        if found, at > 0 { lastPlace = at }
        if found { lastOpened = item }
        // (Requests from two places far apart count from when this item first moves: `farNow`.)
        if farBase == nil, found, let before = farLookedAt, at > before, at - before < 5 { farBase = stream?.farAsksNow() ?? 0 }
        farLookedAt = found ? at : nil
        let length = item.duration.seconds
        let over = found && length.isFinite && length > 0 && position >= length - 1
        let moving = broken || (opened ? p.timeControlStatus != .paused || stoppedItself : !pausedBySomeone)
        // (One playing on another screen is left alone unless its item has failed: that one is opened again here.)
        let wants = !over && (broken || !p.isExternalPlaybackActive) && moving
        var loaded = position
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let from = range.start.seconds, to = range.end.seconds
            if from.isFinite, to.isFinite, from <= position + 1, to > loaded { loaded = to }
        }
        // (The Mac's uptime stands still while it sleeps: a film on a sleeping Mac isn't taken for a frozen one.)
        let now = FilmFreeze.Look(at: ProcessInfo.processInfo.systemUptime, position: position, loaded: loaded,
                                  bytes: broughtBefore + (stream?.broughtNow() ?? 0), wantsToPlay: wants, failed: broken)
        return (freeze.look(now), position, wants)
    }

    /// Opens the film again at [seconds] in the window that's up, [playing] (or paused there, for one someone had
    /// paused): a new item, and for a film from Google a new stream, so whatever the old ones were stuck on goes
    /// with them. The item to watch from here on.
    private func reopen(_ p: AVPlayer, _ play: PhonePlay, at seconds: Double, playing: Bool) -> AVPlayerItem {
        let next: AVPlayerItem
        switch play.source {
        case .url(let u):
            next = AVPlayerItem(url: u)
        case .drive(let id):
            broughtBefore += stream?.broughtNow() ?? 0
            farBefore = farNow()
            farBase = nil
            farLookedAt = nil
            let s = DriveStream(fileID: id, name: play.title)
            stream = s
            next = AVPlayerItem(asset: s.asset())
        }
        PhonePlayback.playing(next)
        var on = play
        on.start = seconds.isFinite ? max(0, seconds) : 0
        lastPlace = on.start
        // On its way to its place from here, until the loop that watches it has taken it there: nothing is kept of
        // where it says it is meanwhile (`report`). It's told to play before it's open, and when the early ask for
        // its place didn't take it played from 0:00 for up to half a second, which could be kept as the film's place.
        placing = true
        stoppedItself = false
        watchStalls(next, p, play)
        p.replaceCurrentItem(with: next)
        PhonePlayback.seekAhead(p, on)
        if playing { PhonePlayback.startPlaying(p) }
        return next
    }

    /// A film is open in its window (Space is its own there, not the TV's: see `SpaceKey`).
    var isOpen: Bool { player != nil }

    /// [chosen]: the sound, the subtitles and the speed chosen in the app's own player, for a film it hands back
    /// part-way (`MacOwnPlayer.giveToApple`).
    func present(_ play: PhonePlay, chosen: PhonePlayback.Choices? = nil) {
        // The same viewing, already in a window (handed back by the app's own player): it goes on in that window,
        // which is taken over as it stands (`giveWindow`). Closed and built again at every rescue, a film in full
        // screen dropped to a window on the desktop, and the app came to the front over whatever was being done.
        // (Another film, or the same one started afresh with Play, closes it and opens its own.)
        let kept = giveWindow(for: play) ?? MacOwnPlayer.shared.giveWindow(for: play)
        closeForAnother(for: play)
        MacOwnPlayer.shared.closeForAnother(for: play)
        current = play
        chosenElsewhere = chosen
        // An episode's season, listed as it starts (from Continue Watching it plays without its show's page): the one
        // after it then goes in Continue Watching as this one ends, on every device (`DriveLibrary.listSeason`).
        if !MacFilmCheck.on { Task { await DriveLibrary.shared.listSeason(of: play.key) } }
        let item: AVPlayerItem
        switch play.source {
        case .url(let u):
            item = AVPlayerItem(url: u)
        case .drive(let id):
            let s = DriveStream(fileID: id, name: play.title)
            stream = s
            item = AVPlayerItem(asset: s.asset())
        }
        PhonePlayback.quickStart(item)
        let p = AVPlayer(playerItem: item)
        player = p
        PhonePlayback.seekAhead(p, play)
        stalls = 0
        freeze = FilmFreeze(reopensAtMost: Self.reopensAtMost)
        checkStuck = false
        stoppedItself = false
        pausedBySomeone = false
        broughtBefore = 0
        farBefore = 0
        farBase = nil
        farLookedAt = nil
        idleStalls = 0
        lastPlace = play.start > 5 ? play.start : 0
        placing = false
        leftStart = false
        reported = nil
        lastOpened = nil
        handingOver = false
        unexplainedStopAt = nil
        watchStalls(item, p, play)
        watchPauses(p, play)

        let view = AVPlayerView()
        appleView = view
        appleFullScreen = false
        applePicture = false
        // (Only heard, for `giveWindow`: what the view does about full screen and picture in picture is left to it.)
        view.delegate = self
        view.pictureInPictureDelegate = self
        view.player = p
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.allowsPictureInPicturePlayback = true
        // The player fills a view of the window's own, which hears the pointer move over the window (also while
        // another app is in front): the title bar comes back with it (`rest`).
        let film = FilmView(frame: NSRect(x: 0, y: 0, width: 1120, height: 630))
        view.frame = film.bounds
        view.autoresizingMask = [.width, .height]
        film.addSubview(view)
        film.onPointer = { [weak self] in self?.pointerMoved() }
        let w: NSWindow
        if let kept {
            // Only what fills it changes. Not moved, resized, brought forward or made the keyboard's window, and the
            // app isn't brought forward: in full screen it stays in full screen, behind other work it stays behind.
            w = kept
            w.title = play.title
            w.contentView = film
            w.initialFirstResponder = view
            w.delegate = self
            // The keyboard is the player's in it (it was the last picture's, which has gone): Space pauses, the
            // arrows step, now if the window has the keyboard and whenever it next does.
            w.makeFirstResponder(view)
        } else {
            w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 630),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
            w.title = play.title
            w.titlebarAppearsTransparent = true
            // Dark whatever the Mac's appearance: the title and the buttons sit over the film (in Light Mode the
            // title was dark on it).
            w.appearance = NSAppearance(named: .darkAqua)
            w.backgroundColor = .black
            w.isReleasedWhenClosed = false
            w.contentView = film
            // The player has the keyboard from the start (Space pauses, the arrows step), without a click on it first.
            w.initialFirstResponder = view
            w.contentAspectRatio = NSSize(width: 16, height: 9)
            w.delegate = self
            w.center()
            // Where it was last left, and as big (the middle of the screen the first time). The name is one window's
            // at a time: if the last film's window still has it, its place is read without it.
            if !w.setFrameAutosaveName(Self.frameName) { _ = w.setFrameUsingName(Self.frameName) }
            w.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        window = w

        ticker = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 10, preferredTimescale: 1), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.report() }
        }
        pointerAt = Date()
        resting = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 1), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rest() }
        }
        watch = Task { [weak self] in
            // Playing as soon as the file is open; a file Apple's player can't open, the source out of reach, or no
            // start in time: said over the player. Watched for as long as the film is open (`look`): one that
            // freezes, or fails part-way with the connection gone, is opened again where it was, and why is said
            // only when that hasn't helped. Google's own refusals are said at once.
            var item = item
            var play = play
            var opened = false
            // The first item's formats are written down, and it plays as it opens; one opened again for a film
            // someone had paused stays paused.
            var first = true
            var playWhenOpen = true
            var old: AVPlayerItem?
            var noted: AVPlayerItem?
            var failedWords: String?
            var looks = 0
            var turn = 0
            while true {
                guard let self, self.player === p else { return }
                // What the stream heard from Google or the connection, when it did (the player passes on a number).
                if item.status == .failed, noted !== item {
                    noted = item
                    let refusal = self.stream?.refusalNow()
                    let words = refusal ?? PhonePlayback.failure(self.stream?.recentFailure ?? item.error, play)
                    Diagnostics.shared.notePlayback("\(play.title): couldn’t play (\(PhonePlayback.errorTrail(item))): \(words)")
                    // Google's daily limit for the file: a copy of it may play (not asked of a copy that was refused too).
                    if self.stream?.overLimitNow() == true, case .drive(let id) = play.source, play.copyOf == nil {
                        await self.overLimit(play, id: id)
                        return
                    }
                    // Saved over in Drive since its start was fetched ahead, before it had started: opened again on a
                    // new stream, which asks Google for the new file's start (`DriveStream.savedOverNow`).
                    if refusal == nil, !self.begun, self.stream?.savedOverNow() == true {
                        Diagnostics.shared.notePlayback("\(play.title): saved over in Drive as it opened: opened again")
                        item = self.reopen(p, play, at: play.start, playing: false)
                        opened = false
                        continue
                    }
                    // Google refusing the file, or a film that never started: said. One that had started is opened
                    // again a few seconds on (below).
                    if refusal != nil || !self.begun {
                        // One Apple's player can't open, with nothing heard from Google or the connection: the app's
                        // own player has it before anything is said, as on an iPhone.
                        if refusal == nil, self.stream?.recentFailure == nil,
                           self.toOwnPlayer(play, at: play.start, asks: nil, why: "couldn’t play, \(PhonePlayback.errorTrail(item))") { return }
                        self.failed(words)
                        return
                    }
                    failedWords = words
                    // With the stream sound it's the player that failed: the app's own player has the film from where
                    // it was (not one someone has paused: it would start playing there).
                    if !self.pausedBySomeone,
                       self.toOwnPlayer(play, at: self.lastPlace, asks: nil, why: "couldn’t go on, \(PhonePlayback.errorTrail(item))") { return }
                }
                if !opened, item.status == .readyToPlay {
                    opened = true
                    if first { PhonePlayback.noteFormats(of: item, title: play.title) }
                    // To its place, waited for five seconds at most, and what was chosen in the player (its sound,
                    // its subtitles: a new item starts with its own), not waited for at all. Nothing asked of
                    // Apple's player may park this loop: a seek on an item that has stopped is never answered, nor
                    // are the tracks of one that never opened, and with the loop parked nothing looked at the film
                    // again for the rest of it.
                    self.placing = true
                    let now = item, place = play, from = old
                    let reopenedPaused = !first && !playWhenOpen
                    let landed = Task { @MainActor [weak self] in
                        await PhonePlayback.toResumePoint(p, place)
                        guard let self, self.player === p, p.currentItem === now else { return }
                        // A paused film opened again where its place was kept stands at the keyframe nearest it, up
                        // to two seconds off: that's the same place, not a move. (Kept as one, it was stamped as the
                        // family's newest as the window closed or the app quit, over wherever a TV had got to since.)
                        if reopenedPaused, let kept = self.reported, abs(kept - place.start) < 0.5 {
                            let at = p.currentTime().seconds
                            if at.isFinite { self.reported = at }
                        }
                        self.placing = false
                    }
                    if let from { Task { @MainActor in await PhonePlayback.carryChoices(from: from, to: now) } }
                    await PhonePlayback.wait(for: landed, atMost: 5)
                    guard self.player === p, p.currentItem === item else { continue }
                    // What was chosen in the app's own player, for a film it handed back: picked before the film is
                    // told to play, and waited for two seconds at most (an item that never answers must not keep
                    // the film from starting). It came back with the file's own sound, no subtitles and its own speed.
                    if let chosen = self.chosenElsewhere {
                        self.chosenElsewhere = nil
                        let picked = Task { await PhonePlayback.apply(chosen, to: now) }
                        await PhonePlayback.wait(for: picked, atMost: 2)
                        guard self.player === p, p.currentItem === item else { continue }
                        if chosen.speed != 1, chosen.speed >= 0.5, chosen.speed <= 2 { p.defaultRate = Float(chosen.speed) }
                    }
                    if playWhenOpen { PhonePlayback.startPlaying(p) }
                    first = false
                    old = nil
                }
                if !self.begun {
                    if opened, p.timeControlStatus == .playing {
                        self.begun = true
                        PhonePlayback.playing(item)
                    } else if !(opened && p.timeControlStatus == .paused && self.pausedBySomeone) {
                        // (Not a film someone paused before its first frame: that one waits for them. One its player
                        // stopped by itself is counted like any other that hasn't started: left out with those
                        // someone paused, it would have stood there for good with nothing said.)
                        looks += 1
                        if looks >= PhonePlayback.startLimit * 20 {
                            self.failed(PhonePlayback.slowerThanFilm(self.stream, item) ?? PhonePlayback.tooSlow)
                            return
                        }
                    }
                }
                turn += 1
                if self.begun, turn % 2 == 0 {
                    if self.checkStuck, p.rate != 0 || !self.stoppedItself {
                        p.pause()
                        self.stoppedItself = true
                    }
                    let broken = item.status == .failed
                    let seen = self.look(p, item, opened: opened)
                    let place = PhonePlayback.clock(seen.at)
                    // Seen reading from two places far apart: to the app's own player before it stops, not after.
                    if seen.wants, !broken, self.toOwnPlayer(play, at: seen.at, asks: 60, why: "seen as it played") { return }
                    switch seen.step {
                    case .none:
                        // Standing still a while: fewer requests made from two places are enough.
                        if self.freeze.still >= self.freeze.nudgeAfter, !broken,
                           self.toOwnPlayer(play, at: seen.at, asks: 20, why: "standing still") { return }
                    case .nudge:
                        if self.toOwnPlayer(play, at: seen.at, asks: 20, why: "standing still") { return }
                        // Waiting until it has enough of the film to play without stopping, and it hasn't: left to.
                        if p.reasonForWaitingToPlay == .toMinimizeStalls, !item.isPlaybackLikelyToKeepUp, !item.isPlaybackBufferFull { break }
                        if self.checkStuck { break }
                        Diagnostics.shared.notePlayback("\(play.title): still at \(place) with its next part in hand (\(Self.standing(p))): told to play")
                        p.playImmediately(atRate: p.defaultRate > 0 ? p.defaultRate : 1)
                    case .reopen:
                        playWhenOpen = !(broken && self.pausedBySomeone)
                        // The app's own player has it, rather than Apple's again (which opens it again only when
                        // that one can't).
                        if playWhenOpen, self.toOwnPlayer(play, at: seen.at, asks: nil,
                                                          why: broken ? "couldn’t go on" : "frozen, \(Self.standing(p))") { return }
                        let head = "\(play.title): \(broken ? "couldn’t go on" : "frozen") at \(place) (\(Self.standing(p)); the player said \(PhonePlayback.errorTrail(item)))"
                        let tail = "; opened again there (time \(self.freeze.reopens))"
                        // What the stream was waiting for, asked before it's let go.
                        if let s = self.stream {
                            s.waiting { words in Diagnostics.shared.notePlayback(head + ": " + words + tail) }
                        } else {
                            Diagnostics.shared.notePlayback(head + ", from the TV" + tail)
                        }
                        // (What was chosen is carried from the last item that opened: one that never did has nothing.)
                        if opened { old = item }
                        play.start = seen.at.isFinite ? max(0, seen.at) : 0
                        item = self.reopen(p, play, at: play.start, playing: playWhenOpen)
                        opened = false
                    case .giveUp:
                        Diagnostics.shared.notePlayback("\(play.title): \(broken ? "couldn’t go on" : "frozen") at \(place) after being opened again \(self.freeze.reopens) times (\(Self.standing(p)))")
                        let heard = self.stream?.recentFailure
                        self.failed(self.stream?.refusalNow() ?? heard.map { PhonePlayback.failure($0, play) }
                                    ?? (broken ? failedWords : nil) ?? PhonePlayback.frozen)
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: self.begun ? 500_000_000 : 50_000_000)
            }
        }
    }

    /// How the player stands, for the Macs' log: playing, stopped by itself, or waiting and what for.
    private static func standing(_ p: AVPlayer) -> String {
        switch p.timeControlStatus {
        case .playing: return "playing"
        case .paused: return "stopped by the player"
        default: return "waiting: " + (p.reasonForWaitingToPlay?.rawValue ?? "no reason given")
        }
    }

    /// Another device had got to [seconds] in the film just started here (`PhonePlayback.catchUp`): moved there, if
    /// it's this film and still where it was started.
    func catchUp(_ play: PhonePlay, to seconds: Double) -> PhonePlayback.CaughtUp {
        guard let p = player, current?.id == play.id else { return .no }
        // (Not begun, or an item just opened still being taken to its place: asked again in a moment.)
        guard begun, !placing else { return .opening }
        // (Begun and not on its way to its place: its first seek has landed, so one before its start was put there
        // by someone.)
        if let not = PhonePlayback.awayFromStart(play, now: p.currentTime().seconds, placed: true) { return not }
        p.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: PhonePlayback.nearEnough, toleranceAfter: PhonePlayback.nearEnough)
        lastPlace = seconds
        return .moved
    }

    /// The app is quitting with a film open here: where it has got to is kept now (`MacAppDelegate`), not as of the
    /// last ten-second look.
    func keepPlace() {
        report()
    }

    // MARK: The film check

    /// The film check is holding the film still, as a player that has stopped by itself would (`checkDo`).
    private var checkStuck = false

    /// The film's window, for a picture of it (`MacFilmCheck`).
    var checkWindow: NSWindow? { window }

    /// The film check's line (`MacFilmCheck`): where the film is, how the player stands and what its stream has
    /// asked for.
    var checkLine: String? {
        guard let p = player, current != nil else { return nil }
        let item = p.currentItem
        let at = p.currentTime().seconds
        var loaded = at
        for value in item?.loadedTimeRanges ?? [] {
            let range = value.timeRangeValue
            let from = range.start.seconds, to = range.end.seconds
            if from.isFinite, to.isFinite, from <= at + 1, to > loaded { loaded = to }
        }
        let status = item.map { $0.status == .readyToPlay ? "open" : $0.status == .failed ? "failed" : "opening" } ?? "no item"
        // (Its speed when it isn't the film's own: one handed back by the app's own player comes with the speed
        // chosen there.)
        let speed = p.rate > 0 && p.rate != 1 ? String(format: ", %g× speed", Double(p.rate)) : ""
        return "Apple’s player at \(PhonePlayback.clock(at)) (\(Self.standing(p)), \(status), loaded to \(PhonePlayback.clock(loaded))\(speed)); "
            + "opened again \(freeze.reopens) times; stream: " + (stream?.askedNow() ?? "none")
    }

    /// Something the film check does to the film, as someone watching would.
    func checkDo(_ what: String, _ value: Double?) {
        guard let p = player else { return }
        switch what {
        case "seek": if let value { p.seek(to: CMTime(seconds: value, preferredTimescale: 600)) }
        case "pause": p.pause()
        case "play": p.play()
        case "close": window?.close()
        case "handover": if let play = current { _ = toOwnPlayer(play, at: p.currentTime().seconds, asks: nil, why: "asked by the film check") }
        // Held still from here on, the way a player that stopped by itself stands: its stream sound, nothing moving.
        case "stick": checkStuck = true
        default: break
        }
    }

    /// Google refused the film with its daily limit: the copy made earlier is played, or one is offered, unless
    /// Google is refusing the other films too (then a copy wouldn't play either, and that is what's said).
    private func overLimit(_ play: PhonePlay, id: String) async {
        let answer = await PhonePlayback.limitAnswer(for: id)
        guard current?.id == play.id, let w = window else { return }
        switch answer {
        case .said(let said):
            failed(said)
        case .copy(let copy):
            present(play.playing(copy: copy, of: id))
        case .offerCopy(let words):
            let offer = NSAlert()
            offer.messageText = PhonePlayback.limitTitle
            offer.informativeText = words ?? PhonePlayback.copyOffer
            offer.addButton(withTitle: "Play a Copy")
            offer.addButton(withTitle: "Not Now")
            guard await offer.beginSheetModal(for: sayingWindow(w)) == .alertFirstButtonReturn else { w.close(); return }
            guard current?.id == play.id else { return }
            // Google makes the copy (it can take a minute for a big film).
            w.title = PhonePlayback.makingCopy
            do {
                let copy = try await GoogleDrive.makeCopy(of: id)
                guard current?.id == play.id else { return }
                Diagnostics.shared.notePlayback("\(play.title): a copy made in Google Drive, played instead")
                present(play.playing(copy: copy, of: id))
            } catch {
                guard current?.id == play.id else { return }
                w.title = play.title
                failed((error as? GoogleDrive.Failure)?.message ?? error.localizedDescription)
            }
        }
    }

    /// Says why it can't play, over the film; OK closes its window. What was playing stops first, where it got to
    /// kept: left as it was, a film slow to start began playing under "It didn't start within 30 seconds" (and one
    /// opened again under "It stopped and couldn't be started again"), with nothing of it kept, and its stream reading
    /// on behind the alert. Said once.
    private func failed(_ words: String) {
        guard let w = window else { return }
        report()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        let host = sayingWindow(w)
        guard host.attachedSheet == nil, w.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Can’t Play This Here"
        alert.informativeText = words
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: host) { _ in w.close() }
    }

    /// The window to say something over: the film's own, or the one Apple's view is in when its own button put the
    /// picture in full screen (a window of the system's: the film's own stays on the desktop behind it, and what was
    /// said there wasn't seen). One in the Dock (picture in picture) comes back for it.
    private func sayingWindow(_ w: NSWindow) -> NSWindow {
        if let shown = appleView?.window, shown !== w, shown.isVisible { return shown }
        if w.isMiniaturized { w.deminiaturize(nil) }
        return w
    }

    private func report() {
        // (Nothing of a film check's film is kept; nor while an item that has just opened is being taken to its
        // place, when it says 0:00.)
        guard begun, !placing, !MacFilmCheck.on, let play = current, let p = player, !PhonePlayback.holdsPlace(play) else { return }
        let pos = p.currentTime().seconds, dur = p.currentItem?.duration.seconds ?? 0
        guard pos.isFinite, pos > 0 else { return }
        // Only once it has moved from where it was started: opened and closed again, a film stamped the place this
        // Mac had for it as the family's newest.
        if !leftStart {
            guard abs(pos - play.start) >= 3 else { return }
            leftStart = true
        }
        // Not the place it has already kept: a film left paused in its window, and gone on with on a TV, stamped its
        // old place as the family's newest again as the window closed (as it would now as the app quits), over
        // wherever the TV had got to.
        if let reported, abs(pos - reported) < 0.5 { return }
        reported = pos
        DriveLibrary.shared.played(play.key, title: play.title, pos: pos * 1000, dur: dur.isFinite ? dur * 1000 : 0)
    }

    // MARK: The title bar

    /// The pointer moved over the film's window: its title bar is back.
    private func pointerMoved() {
        pointerAt = Date()
        titleBar(shown: true)
    }

    /// Each second the film plays: once the pointer has rested three seconds, the title bar (the window's buttons and
    /// the film's name) fades away and the film has the whole window, as in QuickTime. Not while the pointer rests on
    /// the title bar itself, and not in full screen, where the Mac shows and hides the title bar by itself.
    private func rest() {
        guard let w = window, let p = player, p.timeControlStatus == .playing,
              Date().timeIntervalSince(pointerAt) >= 3, !w.styleMask.contains(.fullScreen) else { return }
        let at = w.mouseLocationOutsideOfEventStream
        if at.x >= 0, at.x <= w.frame.width, at.y >= w.contentLayoutRect.maxY, at.y <= w.frame.height { return }
        titleBar(shown: false)
    }

    /// Fades the title bar in or out: the window's three buttons and its title. (Out of sight, it's still there:
    /// the window is moved by it, and the pointer brings it back before anything is clicked.)
    private func titleBar(shown: Bool) {
        // The whole bar: the highest view over the close button that the film's own view isn't inside as well
        // (however the Mac nests the buttons and the title in it).
        guard let w = window, let film = w.contentView, var bar = w.standardWindowButton(.closeButton)?.superview else { return }
        while let above = bar.superview, !film.isDescendant(of: above) { bar = above }
        guard (bar.alphaValue > 0.5) != shown else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            bar.animator().alphaValue = shown ? 1 : 0
        }
    }

    /// Going full screen: the title bar is the Mac's to show there (at the top of the screen), never left faded.
    func windowWillEnterFullScreen(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        pointerMoved()
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        letGo(keepingWindow: false)
    }

    /// Lets go of everything held for the film showing here: where it got to is kept and shared, and its player,
    /// its stream, the loop that watches it and everything that hears of it all go. As its window closes; or
    /// ([keepingWindow]) with the window left up for the player that goes on with the film in it (`giveWindow`).
    /// (Apple's player's own view goes when the window's content does: closed with the window, or replaced in it.
    /// A film in picture in picture ends there as it did when its window closed.)
    private func letGo(keepingWindow: Bool) {
        report()
        // What Google was asked for (what its daily limit for a file counts), for the Macs' log.
        if let s = stream, let play = current {
            let needs = PhonePlayback.rates(s, player?.currentItem).map { String(format: ", the film needs %.0f Mb/s", $0.needs) } ?? ""
            Diagnostics.shared.notePlayback("\(play.title) via request by request: asked Google for \(s.askedNow())\(needs)")
        }
        if !MacFilmCheck.on {
            // Queued, not waited for, as on iPhone: the window froze as it closed while the whole library was written.
            DriveLibrary.shared.flush(wait: false)
            // Watch shows where it was left off at once. (A film going on in the other player, in this window or a new
            // one, hasn't stopped.)
            DriveLibrary.shared.playStopped(handedOn: keepingWindow || goesOn)
            Task { await DriveLibrary.shared.sync() }
        }
        watch?.cancel(); watch = nil
        if let w = stallWatch { NotificationCenter.default.removeObserver(w) }
        stallWatch = nil
        if let w = rateWatch { NotificationCenter.default.removeObserver(w) }
        rateWatch = nil
        if let w = gaveUpWatch { NotificationCenter.default.removeObserver(w) }
        gaveUpWatch = nil
        if let w = endWatch { NotificationCenter.default.removeObserver(w) }
        endWatch = nil
        stoppedItself = false
        pausedBySomeone = false
        if let t = ticker { player?.removeTimeObserver(t) }
        ticker = nil
        if let t = resting { player?.removeTimeObserver(t) }
        resting = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        stream = nil
        current = nil
        begun = false
        lastOpened = nil
        handingOver = false
        appleFullScreen = false
        applePicture = false
        chosenElsewhere = nil
        // Its place is kept already (written each time the window moved): the name is free for the next film's window.
        // (A window that stays up keeps the name, and its place goes on being kept under it: both players use the
        // one name.)
        if !keepingWindow { _ = window?.setFrameAutosaveName("") }
        window?.delegate = nil
        window = nil
    }
}

/// What fills the film's window: Apple's player, in a view that says when the pointer moves over it. Its tracking
/// area covers the whole view whatever is on top of it (the player), in front or not, and is made again whenever the
/// view changes size.
private final class FilmView: NSView {
    var onPointer: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways], owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { onPointer?() }
}
#endif
