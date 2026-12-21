#if os(iOS)
import UIKit
import AVFoundation
import AVKit
import MediaPlayer
import WoodruffKit

/// A Drive film played on this iPhone or iPad by the app's own player (`FilmPlayer`) on its own screen
/// (`PhoneFilmScreen`), in place of Apple's player (`NativePlayer`).
///
/// Apple's player can't play a film whose sound and picture are stored far apart: it reads from both places by
/// turns, is handed the same parts of the film over and over, and after a few minutes stops for good with nothing
/// said (The Hunger Games on an iPad: 822 MB handed to it for 286 MB of film, 410 requests made while it read two
/// places 542 MB apart, no stall, no pause and no error). The app's own player reads each track straight on from
/// its own place, as it does on the Apple TV and as the Android TVs' player does.
///
/// It has the films Apple's player has been seen reading that way on this device, or has stopped on with the film
/// arriving soundly (`remember`): Apple's player hands such a film over as soon as it's seen
/// (`NativePlayer.toOwnPlayer`), from where it is, and the film starts here from then on. Once that has happened to
/// two films on a device, every Drive film starts here on it (`startsHere`): the trouble is that device's player's,
/// not the films' (on the one iPad it was every film played, and each would otherwise stop once before it was
/// handed over). On an iPad every Drive film starts here from the first: what the iPad had learned went with the
/// app whenever it was installed afresh, and until two films had failed in Apple's player again and been waited
/// out, a film there could stand on its picture and never start. A film it can't open, or can't go on with, goes
/// back to Apple's player.
@MainActor
final class PhoneOwnPlayer {
    static let shared = PhoneOwnPlayer()

    /// The films to play here (their library keys), kept on this device.
    private static let filmsKey = "watch.twoPlaceFilms"
    /// Films the app's own player couldn't open or go on with, and when: Apple's player has each for the next ten
    /// minutes (so the two never pass a film back and forth), then the app's own player is tried again. (For as long
    /// as the app ran, one bad moment left a film with Apple's player for days on an iPad that's never closed.)
    private static var gaveUp: [String: Date] = [:]
    private static let gaveUpFor: TimeInterval = 600
    /// How many times running it has given each film up without playing it in between (`start`).
    private static var gaveUpTimes: [String: Int] = [:]
    /// When each film was last opened again here by itself after its player gave up (`tick`).
    private static var openedAgain: [String: Date] = [:]
    static func hasGivenUp(on key: String) -> Bool {
        guard let at = gaveUp[key] else { return false }
        if Date().timeIntervalSince(at) < gaveUpFor { return true }
        gaveUp[key] = nil
        return false
    }

    /// Whether [key] is a film Apple's player has handed over on this device.
    static func knows(_ key: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: filmsKey) ?? []).contains(key)
    }

    /// Whether every Drive film starts in the app's own player on this device: an iPad, always; an iPhone, once
    /// Apple's player has had to hand over two different films here, and the app's own player went on to play each
    /// for a minute or more (`proved`). (Not for the film check, which asks for each player by name.)
    static var startsHere: Bool {
        if UIDevice.current.userInterfaceIdiom == .pad, !PhoneFilmCheck.on { return true }
        return (UserDefaults.standard.stringArray(forKey: provenKey) ?? []).count >= 2
    }
    private static let provenKey = "watch.ownPlayerProven"

    /// The app's own player has played [key], a film handed over to it, for a minute.
    private static func proved(_ key: String) {
        var all = UserDefaults.standard.stringArray(forKey: provenKey) ?? []
        guard !all.contains(key), knows(key) else { return }
        all.append(key)
        if all.count > 20 { all.removeFirst(all.count - 20) }
        UserDefaults.standard.set(all, forKey: provenKey)
    }

    /// [key] is one of its films from now on.
    static func remember(_ key: String) {
        var all = UserDefaults.standard.stringArray(forKey: filmsKey) ?? []
        guard !all.contains(key) else { return }
        all.append(key)
        // The last few hundred: a list that only grows is read every time Play is pressed.
        if all.count > 400 { all.removeFirst(all.count - 400) }
        UserDefaults.standard.set(all, forKey: filmsKey)
    }

    /// [key] is no longer one of its films (the film check starts each run afresh).
    static func forget(_ key: String) {
        var all = UserDefaults.standard.stringArray(forKey: filmsKey) ?? []
        all.removeAll { $0 == key }
        UserDefaults.standard.set(all, forKey: filmsKey)
        var proven = UserDefaults.standard.stringArray(forKey: provenKey) ?? []
        proven.removeAll { $0 == key }
        UserDefaults.standard.set(proven, forKey: provenKey)
        gaveUp[key] = nil
        gaveUpTimes[key] = nil
        openedAgain[key] = nil
    }

    /// The film check's line (`PhoneFilmCheck`): where the film is and how the player, its screen and its stream stand.
    var checkLine: String? {
        guard let play = current else { return nil }
        guard let player else { return "the app’s own player: opening \(play.title)" }
        let n = player.notes
        return "the app’s own player at \(PhonePlayback.clock(player.time)) of \(PhonePlayback.clock(player.length)) (\(player.state)), "
            + "\(n.waits) stops to wait (\(String(format: "%.1f", n.waited)) s), decoders started afresh \(n.mended) times, "
            + "its sound’s clock found stopped \(n.clockStops) times; "
            + "screen: \(screen?.checkLine ?? "none"); stream: \(stream?.askedNow() ?? "none")"
    }

    /// Something the film check does to the film, as someone watching would. False when no film is open here.
    func checkDo(_ what: String, _ value: Double?) -> Bool {
        guard current != nil else { return false }
        guard let player else { return true }
        switch what {
        case "seek": if let value { player.seek(to: value) }
        case "pause": player.pause()
        case "play": player.play()
        default: screen?.checkDo(what, value)
        }
        return true
    }

    /// Said when neither player here could start a film, with the connection and Google sound.
    private static let neither = "It couldn’t be started here. Try again, or play it on a TV."

    /// Whether [play] is one for the app's own player.
    static func plays(_ play: PhonePlay) -> Bool {
        guard case .drive = play.source, !hasGivenUp(on: play.key) else { return false }
        return knows(play.key) || startsHere
    }

    /// Play pressed: plays [play] on this device, in the app's own player when it's one of its films, else in
    /// Apple's. Whichever was showing a film closes first.
    ///
    /// A film the app's own player gave up on a moment ago gets a fresh try with each Play: these are the films
    /// Apple's player stops on, and one slow start here left such a film with Apple's player, to freeze again. Not one
    /// it has given up twice running without playing it in between: that one waits out its ten minutes.
    static func start(_ play: PhonePlay) {
        if (gaveUpTimes[play.key] ?? 0) < 2 { gaveUp[play.key] = nil }
        let here = plays(play)
        noteStart(play, here: here)
        if here {
            NativePlayer.shared.closeForAnother(for: play)
            shared.present(play)
        } else {
            shared.closeForAnother(for: play)
            NativePlayer.shared.present(play)
        }
    }

    /// Which player a Drive film pressed on an iPad starts in, and why, in the Macs' log: a film that then doesn't
    /// start says there which of the two had it. (An iPad only: it's the one device whose films mostly start in the
    /// app's own player, and the one where a film sometimes didn't start.)
    private static func noteStart(_ play: PhonePlay, here: Bool) {
        guard UIDevice.current.userInterfaceIdiom == .pad, case .drive = play.source else { return }
        let why: String
        if here {
            why = startsHere ? "every Drive film starts there on an iPad" : "Apple’s player handed this film over before"
        } else if let at = gaveUp[play.key] {
            why = "the app’s own player gave it up \(Int(Date().timeIntervalSince(at))) s ago, \(gaveUpTimes[play.key] ?? 0) times running"
        } else {
            let proven = (UserDefaults.standard.stringArray(forKey: provenKey) ?? []).count
            why = "not one of the app’s own player’s films (\(proven) of 2 handed over and played there so far)"
        }
        Diagnostics.shared.notePlayback("\(play.title): Play pressed at \(PhonePlayback.clock(play.start)); \(here ? "the app’s own player" : "Apple’s player") has it (\(why))")
    }

    /// A film handed over by Apple's player part-way (`NativePlayer.toOwnPlayer`, which has made sure this player
    /// hasn't just given it up): goes on here, with what was [chosen] there (its sound's language, its subtitles,
    /// its speed) as far as the film has them here.
    static func handOver(_ play: PhonePlay, _ chosen: PhonePlayback.Choices? = nil) {
        NativePlayer.shared.closeForAnother(for: play)
        shared.present(play, chosen: chosen)
    }

    private var screen: PhoneFilmScreen?
    private var player: FilmPlayer?
    private var stream: DriveStream?
    private var index: FilmIndex.Opened?
    private var current: PhonePlay?
    private var ticker: Timer?
    private var opening: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    /// The film has been told to play; it has played (its first frame moved).
    private var begun = false
    private var started = false
    /// The film has moved from where it was started here: only then is where it got to kept (`report`).
    private var leftStart = false
    private var ticks = 0
    /// Why it can't go on has been said.
    private var said = false
    private var presentAttempts = 0
    private var memoryWarnings = 0
    private var watches: [NSObjectProtocol] = []
    private var commands: [(command: MPRemoteCommand, target: Any)] = []
    private var artwork: MPMediaItemArtwork?
    /// Its sound was taken while it played (a call, Siri, an alarm): it plays again when the sound comes back.
    private var pausedBySystem = false
    private var lastState: FilmPlayer.State?
    /// The kept index has been checked against the film Google sends (`tick`).
    private var checkedIndex = false
    /// The picture couldn't be shown at the last look (`isAway`).
    private var wasAway = false
    /// Where the film was at the last look, and for how many looks running it has stood still while it should have
    /// been moving (`tick`).
    private var lastTime = 0.0
    private var stoodStill = 0
    /// How many times the engine had found its sound's clock stopped when the film last moved (`tick`).
    private var clockStopsAtMove = 0
    /// The film has been seen moving here since it was opened: playing, with its time further on at the next look.
    private var seenMoving = false
    /// For how many looks running the app has been put away with the film not in picture in picture (`tick`).
    private var awayLooks = 0
    /// The place last kept for this film (`report`): the same place isn't stamped again as the family's newest.
    private var reported: Double?
    /// What was chosen in Apple's player for a film handed over from it (`handOver`), taken up as the film opens.
    private var chosen: PhonePlayback.Choices?
    /// Seconds the film has played here this time (`proved`).
    private var playedFor = 0
    /// The system has the sound (a call, Siri, an alarm), whether or not the film was playing as it was taken: no
    /// film can move until it's given back.
    private var soundTaken = false

    /// The app is put away and the film isn't in picture in picture: its picture can't be shown, and iOS doesn't let
    /// its decoder work. The film stays stopped there (Play on the Lock Screen or an AirPod does nothing), and is
    /// there, stopped, with its controls, on the way back.
    private var isAway: Bool {
        UIApplication.shared.applicationState == .background && screen?.inPicture != true
    }

    // MARK: Starting

    func present(_ play: PhonePlay, chosen: PhonePlayback.Choices? = nil) {
        guard case .drive(let id) = play.source else {
            NativePlayer.shared.present(play)
            return
        }
        closeForAnother(for: play)
        self.chosen = chosen
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .moviePlayback)
        // Activating can take a moment; not on the main thread, where the screen is being shown.
        DispatchQueue.global(qos: .userInitiated).async { try? audio.setActive(true) }

        let stream = DriveStream(fileID: id, name: play.title)
        let screen = PhoneFilmScreen()
        screen.modalPresentationStyle = .fullScreen
        screen.titleText = play.title
        screen.onGone = { [weak self, weak screen] in
            guard let self, let screen, self.screen === screen else { return }
            self.finish()
            // Closed by someone, at its end, or from what was said over it (not handed on: `closeForAnother`): the
            // app whose sound it stopped (a podcast, music) may play again, as after Apple's player's close.
            NativePlayer.letSoundGo()
        }
        screen.onPictureClosed = { [weak self, weak screen] in
            guard let self, let screen, self.screen === screen else { return }
            self.keepAndShare()
        }
        self.screen = screen
        self.stream = stream
        current = play
        begun = false
        started = false
        leftStart = false
        ticks = 0
        said = false
        presentAttempts = 0
        memoryWarnings = 0
        artwork = nil
        pausedBySystem = false
        lastState = nil
        checkedIndex = false
        wasAway = false
        lastTime = 0
        stoodStill = 0
        clockStopsAtMove = 0
        seenMoving = false
        awayLooks = 0
        reported = nil
        playedFor = 0
        soundTaken = false
        PlayCrumb.note(play.title, "opening", detail: PlayCrumb.memoryLeft)
        if let art = play.art { poster(art, on: screen, play: play) }
        // An episode's season, listed as it starts, as Apple's player's start does (`DriveLibrary.listSeason`).
        Task { await DriveLibrary.shared.listSeason(of: play.key) }
        watch()
        show(screen, tries: 0)
        opening = Task { @MainActor [weak self] in
            await self?.open(play, id: id, stream: stream, screen: screen)
        }
        watchdog = Task { @MainActor [weak self] in
            // Until it's playing, or said why not. Seconds it spends stopped, or with the app put away, don't count.
            var waited = 0
            while true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.current?.id == play.id, !self.started, !self.said else { return }
                if self.player?.state == .playing { return }
                if self.player?.state != .paused, UIApplication.shared.applicationState == .active { waited += 1 }
                if waited >= PhonePlayback.startLimit {
                    // Not started in half a minute. Waiting on Google or the connection: said (Apple's player would
                    // wait on the same). Else Apple's player has it, rather than the film not playing at all (it says
                    // why if it can't start it either).
                    if stream.recentFailure != nil || stream.refusalNow() != nil || stream.waitingOnGoogleNow() {
                        self.failed(stream.refusalNow() ?? stream.recentFailure.map { PhonePlayback.failure($0, play) } ?? PhonePlayback.tooSlow)
                    } else {
                        self.giveToApple(play, at: play.start, "didn’t start within \(PhonePlayback.startLimit) seconds", self.player?.failure)
                    }
                    return
                }
            }
        }
    }

    /// The film's index (kept on this device, or read from Google and kept), then the film from where it was left off.
    private func open(_ play: PhonePlay, id: String, stream: DriveStream, screen: PhoneFilmScreen) async {
        /// The index was the one kept on this device, not read from Google just now.
        var kept = false
        do {
            let index = try await FilmIndex.open(stream, id: id)
            kept = index.file != nil && !index.fresh
            guard current?.id == play.id, self.screen === screen else { return }
            let player = FilmPlayer(asset: index.asset, bytes: stream)
            if PhoneFilmCheck.on, PhoneFilmCheck.mute { player.mute(true) }
            try await player.open()
            guard current?.id == play.id, self.screen === screen, !said else {
                player.close()
                return
            }
            self.index = index
            self.player = player
            screen.attach(player)
            // What was chosen in Apple's player, for a film handed over from it; or here, for one opened again.
            if let chosen {
                PhonePlayback.take(chosen, in: player)
                if chosen.speed != 1, chosen.speed >= 0.5, chosen.speed <= 2 { screen.take(speed: chosen.speed) }
                self.chosen = nil
            }
            player.seek(to: play.start > 5 ? play.start : 0)
            // (Opened with the app already put away, the iPad locked as Play was pressed: it's there, stopped, on the
            // way back, instead of playing unseen to its end and being marked watched.)
            if isAway {
                wasAway = true
                player.pictureAway(true)
            } else {
                player.play()
            }
            begun = true
            commandsOn()
            ticker?.invalidate()
            ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            let film = player.film
            var words: [String] = []
            if let p = film.picture { words.append("picture \(p.codec) \(p.width)×\(p.height)") }
            for s in film.sounds {
                words.append("sound \(s.codec) \(s.channels) channels" + (s.playable ? "" : ", can’t be played here") + (s.id == film.sound ? ", playing" : ""))
            }
            Diagnostics.shared.notePlayback("\(play.title), the app’s own player on \(PhonePlayback.deviceName): " + words.joined(separator: "; "))
        } catch {
            guard current?.id == play.id, self.screen === screen else { return }
            // Saved over in Drive since its start was fetched ahead: opened again on a new stream (`reopenSavedOver`),
            // not handed to Apple's player or said to be one that can't be played.
            if reopenSavedOver(play) { return }
            // The connection or Google failed while the film was being read: said on the film's screen.
            if stream.recentFailure != nil || stream.refusalNow() != nil || error is URLError || error is GoogleDrive.Failure {
                sayOnceUp(why(error), play, screen)
                return
            }
            // It wouldn't open from the index kept on this device: that one is let go, and the film opened again with
            // its index read from Google, before Apple's player has it. (A kept index the film no longer opens from
            // failed the same way at every Play, and each time the film went to Apple's player; one that fails while
            // it plays is let go the same way, `openAgainOrGive`.) Once: the index is fresh the next time round. Not
            // for a picture of a kind this device can't show: that's the film's, whatever index it's read from.
            var cantShow = false
            if let failure = error as? FilmPlayer.Failure, case .cantShow = failure { cantShow = true }
            if kept, !cantShow {
                FilmIndex.forget(id)
                Diagnostics.shared.notePlayback("\(play.title), the app’s own player: couldn’t open it from the index kept here (\(PlayCrumb.trail(error))); its index is read from Google again")
                present(play, chosen: chosen)
                return
            }
            giveToApple(play, at: play.start, "couldn’t open it", error)
        }
    }

    /// Says [words] over the film's screen once the screen is up: an alert put up while it's still coming is refused
    /// without a word.
    private func sayOnceUp(_ words: String, _ play: PhonePlay, _ screen: PhoneFilmScreen) {
        Task { @MainActor [weak self, weak screen] in
            for _ in 0..<50 {
                guard let screen, screen.presentingViewController == nil || screen.isBeingPresented else { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, let screen, self.current?.id == play.id, self.screen === screen else { return }
            self.failed(words)
        }
    }

    /// The app's own player can't open this film or can't go on with it: Apple's player has it for the next ten
    /// minutes (`gaveUp`), from [seconds] in, and says why if it can't play it either.
    private func giveToApple(_ play: PhonePlay, at seconds: Double, _ what: String, _ error: Error?) {
        Self.gaveUp[play.key] = Date()
        Self.gaveUpTimes[play.key, default: 0] += 1
        // One Apple's player handed here because it couldn't start it, and this player can't either: said, on the
        // film's screen. (Passed back, it was another half minute of a player that showed nothing before a word.)
        if !started, NativePlayer.shared.couldntStart(play), let screen {
            Diagnostics.shared.notePlayback("\(play.title): the app’s own player \(what) (\(PlayCrumb.trail(error))), and Apple’s player couldn’t start it before: said")
            sayOnceUp(Self.neither, play, screen)
            return
        }
        Diagnostics.shared.notePlayback("\(play.title): the app’s own player \(what) (\(PlayCrumb.trail(error))); Apple’s player has it for now")
        // (The same play, from there: a catch-up with the family's place that is still asking after it finds it in
        // the other player, `PhonePlayback.catchUp`.)
        var on = play
        on.start = seconds.isFinite ? max(0, seconds) : play.start
        // With the sound, the subtitles and the speed chosen here (or in Apple's player before, for a film that never
        // opened here), as far as Apple's player has them.
        let carried = choicesNow() ?? chosen
        closeForAnother(for: on)
        NativePlayer.shared.present(on, chosen: carried)
    }

    /// Closes the film showing here, without a word (another player, or another film, takes over). [next]: what's
    /// shown instead; the same film goes on there (handed over, or opened again), so it hasn't stopped
    /// (`DriveLibrary.playStopped`).
    func closeForAnother(for next: PhonePlay? = nil) {
        let old = screen
        old?.onGone = nil
        finish(handedOn: next != nil && next?.key == current?.key)
        old?.closeQuietly()
    }

    /// Shows the screen once what it goes over is still (the title's page that asked has closed).
    private func show(_ c: PhoneFilmScreen, tries: Int) {
        guard screen === c, c.presentingViewController == nil else { return }
        let top = NativePlayer.top()
        let busy = top.map { $0.transitionCoordinator != nil || $0.presentedViewController != nil || $0.isBeingPresented || $0.isBeingDismissed } ?? true
        if tries == 0 || (busy && tries < 40) {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: tries == 0 ? 120_000_000 : 50_000_000)
                self?.show(c, tries: tries + 1)
            }
            return
        }
        guard let top else { return }
        presentAttempts += 1
        let attempt = presentAttempts
        // UIKit refuses a presentation silently (the screen under it still changing): looked at a second later, and
        // put up again over whatever is on top then (a few times at most).
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.screen === c, c.presentingViewController == nil, self.presentAttempts == attempt, attempt < 4 else { return }
            self.show(c, tries: 40)
        }
        top.present(c, animated: true)
    }

    /// The title's picture behind the spinner until the first frame shows, and in Now Playing.
    private func poster(_ url: URL, on screen: PhoneFilmScreen, play: PhonePlay) {
        if let image = ImageStore.shared.cached(url) {
            screen.setPoster(image)
            artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            return
        }
        Task { @MainActor [weak self, weak screen] in
            guard let image = await ImageStore.shared.image(url), let self, self.current?.id == play.id else { return }
            screen?.setPoster(image)
            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
    }

    // MARK: While it plays

    private func tick() {
        guard let player, let play = current, let screen else { return }
        ticks += 1
        let state = player.state
        if state == .playing, !started { started = true }
        if state == .playing {
            playedFor += 1
            if playedFor == 60 { Self.proved(play.key) }
        }
        // The app put away with no picture in picture: the film stops, and its picture's decoder is left alone until
        // it's back (`FilmPlayer.pictureAway`). Looked at here every second, whichever way it came to be so: the app
        // left, picture in picture closed or never started, Play pressed from outside the app.
        // (Put away at two looks running, or already known to be: picture in picture starts as the app is put away,
        // and a look in that moment must not stop a film on its way into its small window.)
        awayLooks = isAway ? awayLooks + 1 : 0
        let away = awayLooks >= 2 || (wasAway && awayLooks > 0)
        if away != wasAway {
            wasAway = away
            player.pictureAway(away)
            if !away { player.renewPicture() }
        }
        if away, state == .playing || state == .waiting { player.pause() }
        // The screen stays on while the film plays (this player's picture doesn't hold it on by itself). (Not said of
        // an ended film waiting under something up over it, below: a camera there holds the screen on itself, and
        // this let it go again every second.)
        if state != .ended || screen.presentedViewController == nil {
            UIApplication.shared.isIdleTimerDisabled = state == .playing || state == .waiting
        }
        if state != lastState {
            if lastState == .paused, state == .playing || state == .waiting { PhoneOwnPlayer.wakeSound() }
            lastState = state
            nowPlaying()
        }
        if ticks % 10 == 0 {
            report()
            crumb()
            nowPlaying()
        }
        if state == .ended {
            // Played to its end: closed, where it got to kept (a film that got to its end is marked watched by that).
            report()
            // (Not from under something up over it, a camera opened from an alert: a screen asked to close while it
            // presents something lets go of that first, and the camera being watched went. It closes at the look
            // after that has gone.)
            if screen.presentingViewController != nil, !screen.isBeingDismissed, screen.presentedViewController == nil {
                screen.dismiss(animated: true)
            }
            return
        }
        // The film Google sends must be the one the kept index was read from: a file saved over in Drive under the
        // same name plays as noise from the old index. It's forgotten, and the film opened again from where it is.
        if !checkedIndex, let index, let stream, stream.sizeNow() != nil {
            checkedIndex = true
            if !FilmIndex.stillRight(index, stream), case .drive(let id) = play.source {
                Diagnostics.shared.notePlayback("\(play.title): the film has changed since its index was kept; read again")
                FilmIndex.forget(id)
                var again = play
                again.start = player.time
                present(again, chosen: choicesNow())
                return
            }
        }
        if state == .failed, !said {
            if reopenSavedOver(play) { return }
            let error = player.failure
            // The connection or Google: said. Anything else (Apple's decoder gave up, the file isn't as its index says)
            // is this player's trouble with the film: opened again here, or Apple's player has it.
            // (The device having no room for something comes as the connection's failure too: that one is put right by
            // letting go of the film and opening it again, as on the Apple TV.)
            let noRoom = PlayCrumb.outOfRoom(error) || PlayCrumb.outOfRoom(stream?.recentFailure)
            if !noRoom, stream?.recentFailure != nil || stream?.refusalNow() != nil || error is URLError || error is GoogleDrive.Failure {
                failed(why(error))
            } else {
                openAgainOrGive(play, player, noRoom ? "had no room" : "couldn’t go on", error)
            }
            return
        }
        // A film that should be moving and isn't, with nothing said: playing with its time standing still for ten
        // seconds, or waiting half a minute with nothing owed to it by the stream (the connection isn't what it
        // waits for). Nothing is known to leave it so; if something does, it doesn't stay so.
        let time = player.time
        let moved = abs(time - lastTime) >= 0.05
        let clockStops = player.notes.clockStops
        if moved { clockStopsAtMove = clockStops }
        // Seen moving: playing, and a little further on than at the last look (not the first look of a film taken up
        // part-way, nor a skip). Only that says the film plays here: the state alone said so of one whose time never
        // moved, and the count of times it was given up running started afresh with every Play.
        if state == .playing, !seenMoving, time - lastTime >= 0.05, time - lastTime < 3, ticks > 1 {
            seenMoving = true
            Self.gaveUpTimes[play.key] = nil
        }
        let idle = state == .waiting && stream?.owingNow() == false && stream?.recentFailure == nil
        if !away, !said, !soundTaken, state == .playing || idle, !moved {
            stoodStill += 1
        } else {
            stoodStill = 0
        }
        lastTime = time
        // The engine has found its sound's clock stopped since the film last moved, and is starting it again itself
        // with more patience each time (`FilmPlayer.watchSoundClock`: an output slow to start, speakers over the
        // network, a headset): left to that for as long as three of its tries take (4, 8 and 16 seconds). Opened
        // again at ten seconds, the new engine began with its shortest patience again, and such an output never got
        // the film started.
        let limit = state == .playing ? (clockStops > clockStopsAtMove ? 35 : 10) : 30
        if stoodStill >= limit {
            stoodStill = 0
            openAgainOrGive(play, player, state == .playing ? "stood still while playing" : "waited with nothing to wait for", nil)
            return
        }
    }

    /// The film's stream turned its reads away because the start fetched ahead was another file's: the film was saved
    /// over in Drive since (`DriveStream.savedOverNow`). It's opened again at once on a new stream, as for a kept index
    /// that's no longer the film's (`tick`), from where it was, or where it was to start if it hadn't played. The new
    /// stream asks Google for the file's start itself (a start fetched ahead is taken by the one stream that looks for
    /// it), so this can't come round again. False, and nothing done, when that isn't why it stopped.
    private func reopenSavedOver(_ play: PhonePlay) -> Bool {
        guard !said, let stream, stream.savedOverNow(), stream.refusalNow() == nil else { return false }
        var again = play
        if started, let player { again.start = player.time }
        Diagnostics.shared.notePlayback("\(play.title), the app’s own player: saved over in Drive as it opened: opened again from \(PhonePlayback.clock(again.start))")
        // (With what was chosen in it, or handed over with it from Apple's player if it hadn't opened yet.)
        present(again, chosen: choicesNow() ?? chosen)
        return true
    }

    /// The film can't go on here as it stands ([what]), and it isn't the connection: let go of and opened again here,
    /// from just before where it stopped, as the Apple TV's is (a decoder that gave up or a device with no room is
    /// put right by that). Once in five minutes for a film; a second time so soon, Apple's player has it.
    private func openAgainOrGive(_ play: PhonePlay, _ player: FilmPlayer, _ what: String, _ error: Error?) {
        let at = player.time
        guard Self.openedAgain[play.key].map({ Date().timeIntervalSince($0) > 300 }) ?? true else {
            giveToApple(play, at: at, "\(what) at \(PhonePlayback.clock(at))", error)
            return
        }
        Self.openedAgain[play.key] = Date()
        // Opened from the index kept on this device: read from Google again this time. (A film saved over in Drive
        // with one of the same size, or one that failed before its size was known, played from the old index, failed
        // the same way at every Play, and was never let go.)
        if let index, index.file != nil, !index.fresh, case .drive(let id) = play.source { FilmIndex.forget(id) }
        let from = max(0, at - 3)
        Diagnostics.shared.notePlayback("\(play.title), the app’s own player: \(what) at \(PhonePlayback.clock(at)) (\(PlayCrumb.trail(error))); let go of and opened again from \(PhonePlayback.clock(from)) [\(PlayCrumb.resources)]")
        report()
        var again = play
        again.start = from
        present(again, chosen: choicesNow())
    }

    /// The sound track, the subtitles and the speed chosen here now, for the film opened again.
    private func choicesNow() -> PhonePlayback.Choices? {
        guard let player else { return nil }
        return PhonePlayback.choices(of: player, speed: screen?.speed ?? 1)
    }

    /// Where the film has got to, kept on this device and shared with the family's others now, as the app is put away
    /// or the film's small window is closed there (the film stays open under the app, which iOS then suspends:
    /// nothing was written or shared at that moment, and a TV went on with the film from up to ten minutes back).
    /// Held open by the system for as long as the sharing takes.
    private func keepAndShare() {
        report()
        PhonePlayback.shareAsPutAway()
    }

    /// Another device had got to [seconds] in the film just started here (`PhonePlayback.catchUp`): moved there, if
    /// it's this film and still where it was started.
    func catchUp(_ play: PhonePlay, to seconds: Double) -> PhonePlayback.CaughtUp {
        guard current?.id == play.id else { return .no }
        // (Still being opened, or not playing yet: asked again in a moment.)
        guard let player, started else { return .opening }
        // (Its first seek has landed by the time it has played: one before its start was put there by someone.)
        if let not = PhonePlayback.awayFromStart(play, now: player.time, placed: true) { return not }
        player.seek(to: seconds)
        return .moved
    }

    /// Where the film showing here has got to is kept now (`PhonePlayback.keepPlaces`).
    func keepPlace() {
        report()
    }

    /// Where it got to, once it has played (one that never started would only stamp its old place as the newest).
    private func report() {
        guard started, let player, let play = current else { return }
        let pos = player.time, length = player.length
        guard pos > 0, !PhonePlayback.holdsPlace(play) else { return }
        // Only once it has moved from where it was started: opened and closed again, a film stamped the place this
        // device had for it (which another may have moved on from) as the family's newest.
        if !leftStart {
            guard abs(pos - play.start) >= 3 else { return }
            leftStart = true
        }
        // Not the place it has already kept: a film left paused here stamped the same place as the family's newest
        // every ten seconds, over wherever a TV had got to with it since.
        if let reported, abs(pos - reported) < 0.5 { return }
        reported = pos
        DriveLibrary.shared.played(play.key, title: play.title, pos: pos * 1000, dur: length * 1000)
    }

    /// Where the film has got to and how the memory stands, kept in case the app is ended in the middle (`PlayCrumb`).
    private func crumb() {
        guard let player, let play = current else { return }
        var bits = [String(format: "%.0f s in (the app’s own player)", player.time), PlayCrumb.memoryLeft]
        if memoryWarnings > 0 { bits.append(memoryWarnings == 1 ? "1 memory warning" : "\(memoryWarnings) memory warnings") }
        if let s = stream { bits.append("asked Google for \(s.askedNow())") }
        PlayCrumb.note(play.title, started ? "playing" : "opening", detail: bits.filter { !$0.isEmpty }.joined(separator: ", "))
    }

    /// Memory warnings (less of the film is kept); the app put away (the film stops: its picture can't be shown
    /// there, and it's there, stopped, on the way back); its sound taken by the system and given back; headphones
    /// taken out (it stops, as Apple's player does).
    private func watch() {
        guard watches.isEmpty else { return }
        let center = NotificationCenter.default
        watches.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.current != nil else { return }
                self.memoryWarnings += 1
                self.stream?.shrink()
                self.crumb()
            }
        })
        watches.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.current != nil else { return }
                self.keepAndShare()
                // It stops, unless it has gone into picture in picture (which starts as the app is put away: looked
                // at a moment later).
                let film = self.current?.id
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    guard let self, self.current?.id == film, self.isAway else { return }
                    self.wasAway = true
                    self.player?.pictureAway(true)
                    self.player?.pause()
                }
            }
        })
        watches.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            // The picture's decoder is given the film again from where it is: what it held went with the app.
            MainActor.assumeIsolated {
                guard let self, let player = self.player else { return }
                // (Only when its picture had been away: back from picture in picture the decoder never lost the film,
                // and giving it the film again stopped picture and sound for a moment every time.)
                let was = self.wasAway
                self.wasAway = false
                self.awayLooks = 0
                // (The system doesn't always say when it gives the sound back.)
                self.soundTaken = false
                player.pictureAway(false)
                if was { player.renewPicture() }
            }
        })
        watches.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let kind = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap { AVAudioSession.InterruptionType(rawValue: $0) }
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
            MainActor.assumeIsolated { self?.interrupted(kind, mayResume: options.contains(.shouldResume)) }
        })
        watches.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
            MainActor.assumeIsolated {
                guard let self, reason == .oldDeviceUnavailable else { return }
                self.player?.pause()
            }
        })
    }

    /// Asks for the sound's session again (as `present` does), as a film that was paused plays: after the app was
    /// suspended, or the system took the sound and gave it back, nothing says the session is still this app's, and
    /// this player's sound has no clock without it. Asked for while it's still held, it changes nothing. (Only as
    /// the film plays: asked for on the way back to the app, it would stop another app's music under a paused film.)
    private static func wakeSound() {
        DispatchQueue.global(qos: .userInitiated).async { try? AVAudioSession.sharedInstance().setActive(true) }
    }

    private func interrupted(_ kind: AVAudioSession.InterruptionType?, mayResume: Bool) {
        guard let player, begun, let kind else { return }
        switch kind {
        case .began:
            soundTaken = true
            if player.state == .playing || player.state == .waiting {
                pausedBySystem = true
                player.pause()
            }
        case .ended:
            soundTaken = false
            guard pausedBySystem else { return }
            pausedBySystem = false
            if mayResume, !isAway { player.play() }
        @unknown default:
            break
        }
    }

    // MARK: Saying why not

    private func why(_ error: Error?) -> String {
        guard let play = current else { return PhonePlayback.tooSlow }
        return stream?.refusalNow() ?? PhonePlayback.failure(stream?.recentFailure ?? error, play)
    }

    private func failed(_ words: String) {
        guard let screen, let play = current, !said else { return }
        said = true
        player?.pause()
        Diagnostics.shared.notePlayback("\(play.title), the app’s own player: couldn’t go on: \(words) [the player: \(PlayCrumb.trail(player?.failure)); the stream: \(PlayCrumb.trail(stream?.recentFailure)); \(PlayCrumb.resources)]")
        screen.fail("Can’t Play This Here", words)
    }

    // MARK: The Lock Screen's controls

    private func nowPlaying() {
        guard let player, let play = current else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: play.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.time,
            MPMediaItemPropertyPlaybackDuration: player.length,
            MPNowPlayingInfoPropertyPlaybackRate: player.state == .playing ? (screen?.speed ?? 1.0) : 0.0,
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func commandsOn() {
        commandsOff()
        let center = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ act: @escaping (FilmPlayer, MPRemoteCommandEvent) -> Void) {
            command.isEnabled = true
            let target = command.addTarget { [weak self] event in
                guard let player = self?.player else { return .commandFailed }
                act(player, event)
                return .success
            }
            commands.append((command, target))
        }
        // (Play from the Lock Screen or an AirPod with the app put away and no picture in picture does nothing: the
        // picture can't be shown there.)
        on(center.playCommand) { [weak self] player, _ in
            if self?.isAway != true { player.play() }
        }
        on(center.pauseCommand) { player, _ in player.pause() }
        on(center.togglePlayPauseCommand) { [weak self] player, _ in
            if player.state == .paused || player.state == .ended {
                if self?.isAway != true { player.play() }
            } else {
                player.pause()
            }
        }
        on(center.changePlaybackPositionCommand) { player, event in
            guard let to = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else { return }
            // (Not into the film's last seconds, as with the screen's own bar: `PhoneFilmScreen.scrubEnded`. Dragged
            // to its end on the Lock Screen, the film ended at once, closed, and was marked watched.)
            let length = player.length
            player.seek(to: length > 20 ? min(to, length - 10) : to)
        }
        // A keyboard's next and previous keys, an AirPod pressed twice or three times, and the Lock Screen's two
        // buttons beside Play (they come as the next and the previous track): ten seconds on or back, as the screen's
        // own two buttons go (`PhoneFilmScreen.step`). Nothing heard them, and the keys did nothing.
        func skip(_ player: FilmPlayer, _ seconds: Double) {
            let length = player.length
            let to = max(0, player.time + seconds)
            player.seek(to: length > 0 ? min(to, max(0, length - 1)) : to)
        }
        on(center.nextTrackCommand) { player, _ in skip(player, 10) }
        on(center.previousTrackCommand) { player, _ in skip(player, -10) }
    }

    private func commandsOff() {
        for c in commands { c.command.removeTarget(c.target) }
        commands = []
    }

    // MARK: Ending

    /// How it went, for the Macs' log.
    private func notePlayback() {
        guard let player, let play = current, let stream else { return }
        let n = player.notes
        let waits = n.waits == 1 ? "1 stop to wait" : "\(n.waits) stops to wait"
        // (Its sound's clock found stopped: said when it happened, so an output that is slow to start shows in the log.)
        let clock = n.clockStops == 0 ? "" : ", its sound’s clock found stopped \(n.clockStops) time\(n.clockStops == 1 ? "" : "s")"
        Diagnostics.shared.notePlayback("\(play.title) via the app’s own player on \(PhonePlayback.deviceName): \(waits) (\(String(format: "%.1f", n.waited)) s)\(clock), asked Google for \(stream.askedNow())")
    }

    /// [handedOn]: the film goes on in another player here (handed over, or opened again).
    private func finish(handedOn: Bool = false) {
        guard current != nil else { return }
        report()
        if begun { notePlayback() }
        // Closed with the app away (it played to its end in its small window over another app).
        let away = UIApplication.shared.applicationState != .active
        // Queued, not waited for: the page the film closes back to froze while the whole library was written.
        if !away { DriveLibrary.shared.flush(wait: false) }
        // Watch shows where it was left off at once.
        DriveLibrary.shared.playStopped(handedOn: handedOn)
        if away {
            // Shared with the system holding the app open until that's done, as Apple's player's close does
            // (`NativePlayer.finish`): left to a plain sync, the app could be suspended part-way through it.
            PhonePlayback.shareAsPutAway()
        } else {
            Task { await DriveLibrary.shared.sync() }
        }
        ticker?.invalidate()
        ticker = nil
        opening?.cancel()
        opening = nil
        watchdog?.cancel()
        watchdog = nil
        commandsOff()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        UIApplication.shared.isIdleTimerDisabled = false
        screen?.detach()
        player?.close()
        player = nil
        stream = nil
        index = nil
        current = nil
        screen = nil
        artwork = nil
        pausedBySystem = false
        PlayCrumb.clear()
    }
}

/// The view the film's picture is drawn in: Apple's display layer for frames handed to it one at a time.
private final class PhoneFilmPictureView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

/// The app's own player's screen on an iPhone or iPad: the film's picture, its subtitles, and controls that come
/// with a tap and go again by themselves: Close, the film's name, ten seconds back, Play or Pause, ten seconds on, a
/// bar to move through the film, and the sound tracks and subtitles to choose from.
final class PhoneFilmScreen: UIViewController {
    var onGone: (() -> Void)?
    /// Its small window (picture in picture) was closed with the app put away: the film has stopped there.
    var onPictureClosed: (() -> Void)?
    var titleText = "" { didSet { if isViewLoaded { titleLabel.text = titleText } } }

    private var player: FilmPlayer?
    private let picture = PhoneFilmPictureView()
    private let posterView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let wordsLabel = UILabel()
    private let controls = UIView()
    private let titleLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private let tracksButton = UIButton(type: .system)
    private let pictureButton = UIButton(type: .system)
    private let routeButton = AVRoutePickerView()
    /// Picture in picture for this film's own display layer, where the device has it.
    private var pip: AVPictureInPictureController?
    /// The film is in picture in picture (or going into it).
    private(set) var inPicture = false
    /// How fast it plays (the Speed menu).
    private(set) var speed = 1.0
    private let backButton = UIButton(type: .system)
    private let playButton = UIButton(type: .system)
    private let forwardButton = UIButton(type: .system)
    private let slider = UISlider()
    private let elapsedLabel = UILabel()
    private let leftLabel = UILabel()
    private var refresher: Timer?
    private var hider: Timer?
    private var scrubbing = false
    /// The film's first frame has shown: the title's picture is gone for good.
    private var shown = false
    private var poster: UIImage?

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { controls.alpha == 0 }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }

    // A keyboard (an iPad in a keyboard case): Space plays and pauses, the arrows go ten seconds back and on, and
    // Escape closes, as in Apple's player. (Its Play/Pause and skip keys come through the Lock Screen's controls:
    // `PhoneOwnPlayer.commandsOn`.)
    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let keys: [(String, Selector)] = [
            (" ", #selector(playPause)), (UIKeyCommand.inputLeftArrow, #selector(back)),
            (UIKeyCommand.inputRightArrow, #selector(forward)), (UIKeyCommand.inputEscape, #selector(close)),
        ]
        return keys.map { key, action in
            let command = UIKeyCommand(input: key, modifierFlags: [], action: action)
            // (Ahead of what the system does with these keys: moving the focus, scrolling.)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // (So the keys above reach this screen.)
        becomeFirstResponder()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        picture.frame = view.bounds
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        picture.display.videoGravity = .resizeAspect
        picture.display.backgroundColor = UIColor.black.cgColor
        view.addSubview(picture)

        posterView.frame = view.bounds
        posterView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        posterView.contentMode = .scaleAspectFill
        posterView.clipsToBounds = true
        posterView.alpha = 0.6
        posterView.image = poster
        view.addSubview(posterView)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()
        view.addSubview(spinner)

        wordsLabel.numberOfLines = 0
        wordsLabel.textAlignment = .center
        wordsLabel.textColor = .white
        wordsLabel.font = .systemFont(ofSize: UIDevice.current.userInterfaceIdiom == .pad ? 28 : 19, weight: .semibold)
        wordsLabel.layer.shadowColor = UIColor.black.cgColor
        wordsLabel.layer.shadowOpacity = 1
        wordsLabel.layer.shadowRadius = 3
        wordsLabel.layer.shadowOffset = .zero
        wordsLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wordsLabel)

        controls.frame = view.bounds
        controls.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controls.backgroundColor = UIColor.black.withAlphaComponent(0.4)
        view.addSubview(controls)

        titleLabel.text = titleText
        titleLabel.textColor = .white
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textAlignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail

        closeButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        closeButton.accessibilityLabel = "Close"
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)

        tracksButton.setImage(UIImage(systemName: "ellipsis.circle"), for: .normal)
        tracksButton.accessibilityLabel = "Speed, Audio and Subtitles"
        tracksButton.showsMenuAsPrimaryAction = true

        pictureButton.setImage(UIImage(systemName: "pip.enter"), for: .normal)
        pictureButton.accessibilityLabel = "Picture in Picture"
        pictureButton.addTarget(self, action: #selector(togglePicture), for: .touchUpInside)
        pictureButton.isHidden = !AVPictureInPictureController.isPictureInPictureSupported()

        // Where the sound goes (AirPods, a speaker). The picture stays here: see `PhoneOwnPlayer`.
        routeButton.tintColor = .white
        routeButton.activeTintColor = .white
        routeButton.prioritizesVideoDevices = false

        let big = UIImage.SymbolConfiguration(pointSize: 34, weight: .semibold)
        let huge = UIImage.SymbolConfiguration(pointSize: 46, weight: .semibold)
        backButton.setImage(UIImage(systemName: "gobackward.10", withConfiguration: big), for: .normal)
        backButton.accessibilityLabel = "Back 10 Seconds"
        backButton.addTarget(self, action: #selector(back), for: .touchUpInside)
        playButton.setImage(UIImage(systemName: "pause.fill", withConfiguration: huge), for: .normal)
        playButton.accessibilityLabel = "Pause"
        playButton.addTarget(self, action: #selector(playPause), for: .touchUpInside)
        forwardButton.setImage(UIImage(systemName: "goforward.10", withConfiguration: big), for: .normal)
        forwardButton.accessibilityLabel = "Forward 10 Seconds"
        forwardButton.addTarget(self, action: #selector(forward), for: .touchUpInside)

        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.3)
        slider.addTarget(self, action: #selector(scrubBegan), for: .touchDown)
        slider.addTarget(self, action: #selector(scrubMoved), for: .valueChanged)
        slider.addTarget(self, action: #selector(scrubEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        for label in [elapsedLabel, leftLabel] {
            label.textColor = .white
            label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        }
        leftLabel.textAlignment = .right

        for v in [titleLabel, closeButton, tracksButton, pictureButton, routeButton, backButton, playButton, forwardButton, slider, elapsedLabel, leftLabel] as [UIView] {
            v.tintColor = .white
            v.translatesAutoresizingMaskIntoConstraints = false
            controls.addSubview(v)
        }

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            wordsLabel.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 24),
            wordsLabel.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -24),
            wordsLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            wordsLabel.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -28),

            closeButton.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 12),
            closeButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            closeButton.widthAnchor.constraint(equalToConstant: 44),
            closeButton.heightAnchor.constraint(equalToConstant: 44),

            tracksButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
            tracksButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            tracksButton.widthAnchor.constraint(equalToConstant: 44),
            tracksButton.heightAnchor.constraint(equalToConstant: 44),

            routeButton.trailingAnchor.constraint(equalTo: tracksButton.leadingAnchor, constant: -4),
            routeButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            routeButton.widthAnchor.constraint(equalToConstant: 44),
            routeButton.heightAnchor.constraint(equalToConstant: 44),

            pictureButton.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: 4),
            pictureButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            pictureButton.widthAnchor.constraint(equalToConstant: 44),
            pictureButton.heightAnchor.constraint(equalToConstant: 44),

            titleLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: pictureButton.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: routeButton.leadingAnchor, constant: -8),

            playButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            playButton.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            playButton.widthAnchor.constraint(equalToConstant: 80),
            playButton.heightAnchor.constraint(equalToConstant: 80),
            backButton.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            backButton.trailingAnchor.constraint(equalTo: playButton.leadingAnchor, constant: -44),
            backButton.widthAnchor.constraint(equalToConstant: 64),
            backButton.heightAnchor.constraint(equalToConstant: 64),
            forwardButton.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            forwardButton.leadingAnchor.constraint(equalTo: playButton.trailingAnchor, constant: 44),
            forwardButton.widthAnchor.constraint(equalToConstant: 64),
            forwardButton.heightAnchor.constraint(equalToConstant: 64),

            slider.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 20),
            slider.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -20),
            slider.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -34),
            elapsedLabel.leadingAnchor.constraint(equalTo: slider.leadingAnchor),
            elapsedLabel.topAnchor.constraint(equalTo: slider.bottomAnchor, constant: 2),
            leftLabel.trailingAnchor.constraint(equalTo: slider.trailingAnchor),
            leftLabel.topAnchor.constraint(equalTo: slider.bottomAnchor, constant: 2),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.delegate = self
        view.addGestureRecognizer(tap)
        // Twice, or a pinch: the picture fills the screen, or fits inside it, as in Apple's player.
        let twice = UITapGestureRecognizer(target: self, action: #selector(toggleFill))
        twice.numberOfTapsRequired = 2
        twice.delegate = self
        view.addGestureRecognizer(twice)
        tap.require(toFail: twice)
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        showControls(true, animated: false)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onGone?() }
    }

    // MARK: The film check

    /// How the screen stands, for the film check's line.
    var checkLine: String {
        "controls \(controls.alpha > 0 ? "showing" : "hidden"), spinner \(spinner.isAnimating ? "on" : "off"), "
            + "poster \(shown ? "gone" : "up"), bar \(elapsedLabel.text ?? "") \(leftLabel.text ?? ""), speed \(speed), "
            + "\(inPicture ? "in picture in picture" : "full screen"), "
            + "picture layer \(picture.display.sampleBufferRenderer.status == .failed ? "failed" : "ok"), "
            + "fill \(picture.display.videoGravity == .resizeAspectFill), words \(wordsLabel.text ?? "none")"
    }

    /// Something the film check does on the screen, as a tap on that control would.
    func checkDo(_ what: String, _ value: Double?) {
        switch what {
        case "controls": showControls(true)
        case "hide": showControls(false)
        case "speed":
            if let value {
                speed = value
                player?.speed(value)
                tracksMenu()
            }
        case "fill": toggleFill()
        case "pip": togglePicture()
        case "back": back()
        case "forward": forward()
        case "playpause": playPause()
        case "words": if let first = player?.film.words.first { player?.choose(words: first.id) }
        case "close": close()
        default: break
        }
    }

    // MARK: The film

    /// The film's picture goes to this screen, and its state and subtitles are followed.
    func attach(_ player: FilmPlayer) {
        self.player = player
        loadViewIfNeeded()
        player.show(on: picture.display.sampleBufferRenderer)
        player.onChange = { [weak self] in self?.changed() }
        player.onWords = { [weak self] line in self?.wordsLabel.text = line }
        if pip == nil, AVPictureInPictureController.isPictureInPictureSupported() {
            let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: picture.display, playbackDelegate: self)
            let made = AVPictureInPictureController(contentSource: source)
            made.delegate = self
            // Leaving the app while it plays: it goes on in its small window, as Apple's player's does.
            made.canStartPictureInPictureAutomaticallyFromInline = true
            pip = made
        }
        refresher?.invalidate()
        refresher = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        changed()
    }

    /// The film is over for this screen.
    func detach() {
        refresher?.invalidate()
        refresher = nil
        hider?.invalidate()
        hider = nil
        player?.onChange = nil
        player?.onWords = nil
        player = nil
        if let pip, pip.isPictureInPictureActive { pip.stopPictureInPicture() }
        pip = nil
        inPicture = false
    }

    /// Plays at [times] the speed from here on (what was chosen in the player the film came from).
    func take(speed times: Double) {
        speed = times
        player?.speed(times)
        tracksMenu()
    }

    func setPoster(_ image: UIImage) {
        poster = image
        if isViewLoaded, !shown { posterView.image = image }
    }

    /// Closes without a word (another player, or another film, takes over): once it has finished coming up, if it's
    /// still on its way (a screen can't be taken down while it's being put up, and stayed behind the next player).
    func closeQuietly() {
        // From below, so that anything up over the film's screen (a menu, its words) goes with it: a screen asked to
        // dismiss while it presents something lets go of only that, and stayed behind the next film, black.
        if isBeingPresented, let coming = transitionCoordinator {
            coming.animate(alongsideTransition: nil) { [weak self] _ in
                self?.presentingViewController?.dismiss(animated: false)
            }
        } else if let under = presentingViewController {
            under.dismiss(animated: false)
        }
    }

    /// Says why the film can't play, over the screen; OK closes it. With something up over the screen (its menu, a
    /// camera opened from an alert), said once that has gone: unsaid, the film stood still for good with no word.
    func fail(_ title: String, _ words: String) {
        guard presentedViewController == nil else {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.presentingViewController != nil, !self.isBeingDismissed else { return }
                self.fail(title, words)
            }
            return
        }
        let alert = UIAlertController(title: title, message: words, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in self?.dismiss(animated: true) })
        present(alert, animated: true)
    }

    /// The film's state or its tracks changed.
    private func changed() {
        tracksMenu()
        refresh()
    }

    private func refresh() {
        guard let player, isViewLoaded else { return }
        let state = player.state
        let waiting = state == .waiting || state == .idle
        if waiting != spinner.isAnimating { waiting ? spinner.startAnimating() : spinner.stopAnimating() }
        if state == .playing, !shown {
            shown = true
            UIView.animate(withDuration: 0.25, animations: { self.posterView.alpha = 0 }, completion: { _ in self.posterView.removeFromSuperview() })
            hideSoon()
        }
        let playing = state == .playing || state == .waiting
        let symbol = playing ? "pause.fill" : "play.fill"
        if playButton.accessibilityIdentifier != symbol {
            playButton.accessibilityIdentifier = symbol
            playButton.accessibilityLabel = playing ? "Pause" : "Play"
            playButton.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 46, weight: .semibold)), for: .normal)
            // The small window's own play button follows.
            pip?.invalidatePlaybackState()
            // Stopped without anyone touching the screen (the iPad locked, headphones pulled out, a call): its controls
            // show, and stay while it's stopped. A still picture with nothing over it looked like a film that had frozen.
            if !playing, shown, controls.alpha == 0, state == .paused { showControls(true) }
            // Playing again without anyone touching the screen (Siri or a call over, Play on headphones or in its
            // small window): the controls go by themselves again. Their one timer had run out while it was stopped,
            // and they stayed over the picture until a tap.
            if playing, controls.alpha > 0 { hideSoon() }
        }
        let length = player.length
        guard !scrubbing else { return }
        let time = min(player.time, length > 0 ? length : player.time)
        slider.maximumValue = Float(max(length, 1))
        slider.value = Float(time)
        labels(time, length)
    }

    private func labels(_ time: Double, _ length: Double) {
        elapsedLabel.text = Self.clock(time)
        leftLabel.text = length > 0 ? "-" + Self.clock(max(0, length - time)) : ""
    }

    /// "1:02:03" or "2:03".
    private static func clock(_ seconds: Double) -> String {
        let s = seconds.isFinite ? Int(min(max(0, seconds), 1e15)) : 0   // (a damaged index's length stopped the app)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Sound tracks and subtitles

    /// A track's language in words ("English"), or [other] when the file doesn't say.
    private static func language(_ code: String?, else other: String) -> String {
        guard let code, !code.isEmpty, code != "und" else { return other }
        return Locale.current.localizedString(forIdentifier: code) ?? code
    }

    private func tracksMenu() {
        guard let player, isViewLoaded else { return }
        let film = player.film
        let sounds = film.sounds.filter { $0.playable }
        var sections: [UIMenu] = []
        let speeds: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]
        sections.append(UIMenu(title: "Speed", options: .displayInline, children: speeds.map { times in
            UIAction(title: times == 1 ? "Normal" : String(format: "%g×", times), state: times == speed ? .on : .off) { [weak self] _ in
                guard let self else { return }
                self.speed = times
                self.player?.speed(times)
                self.tracksMenu()
            }
        }))
        if sounds.count > 1 {
            let actions = sounds.enumerated().map { i, s in
                UIAction(title: Self.language(s.language, else: "Track \(i + 1)") + " · \(s.channels) channels",
                         state: s.id == film.sound ? .on : .off) { [weak self] _ in self?.player?.choose(sound: s.id) }
            }
            sections.append(UIMenu(title: "Audio", options: .displayInline, children: actions))
        }
        if !film.words.isEmpty {
            var actions = [UIAction(title: "Off", state: film.showing == nil ? .on : .off) { [weak self] _ in
                self?.player?.choose(words: nil)
                self?.wordsLabel.text = nil
            }]
            actions += film.words.enumerated().map { i, w in
                UIAction(title: Self.language(w.language, else: "Track \(i + 1)"), state: w.id == film.showing ? .on : .off) { [weak self] _ in
                    self?.player?.choose(words: w.id)
                }
            }
            sections.append(UIMenu(title: "Subtitles", options: .displayInline, children: actions))
        }
        tracksButton.menu = UIMenu(children: sections)
    }

    // MARK: The controls

    private func showControls(_ on: Bool, animated: Bool = true) {
        hider?.invalidate()
        hider = nil
        let change = {
            self.controls.alpha = on ? 1 : 0
            self.setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
        if animated { UIView.animate(withDuration: 0.2, animations: change) } else { change() }
        if on { hideSoon() }
    }

    /// The controls go by themselves four seconds on, while the film plays and nothing is being moved.
    private func hideSoon() {
        hider?.invalidate()
        hider = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let player = self.player else { return }
                // Still waiting (after a skip, or on the way back to the app): looked at again four seconds on.
                // Left at that, nothing hid them once it played.
                if player.state == .waiting {
                    self.hideSoon()
                    return
                }
                guard player.state == .playing, !self.scrubbing, self.tracksButton.isHeld == false else { return }
                self.showControls(false)
            }
        }
    }

    @objc private func tapped() { showControls(controls.alpha == 0) }

    @objc private func close() { dismiss(animated: true) }

    @objc private func togglePicture() {
        guard let pip else { return }
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() } else { pip.startPictureInPicture() }
    }

    @objc private func toggleFill() {
        fill(picture.display.videoGravity != .resizeAspectFill)
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        guard pinch.state == .ended else { return }
        fill(pinch.scale > 1)
    }

    /// The picture fills the screen (its edges cut off), or fits inside it.
    private func fill(_ on: Bool) {
        let to: AVLayerVideoGravity = on ? .resizeAspectFill : .resizeAspect
        guard picture.display.videoGravity != to else { return }
        UIView.animate(withDuration: 0.2) { self.picture.display.videoGravity = to }
    }

    @objc private func playPause() {
        guard let player else { return }
        if player.state == .paused || player.state == .ended { player.play() } else { player.pause() }
        hideSoon()
    }

    @objc private func back() { step(-10) }
    @objc private func forward() { step(10) }

    private func step(_ seconds: Double) {
        guard let player else { return }
        let length = player.length
        let to = max(0, player.time + seconds)
        player.seek(to: length > 0 ? min(to, max(0, length - 1)) : to)
        hideSoon()
    }

    @objc private func scrubBegan() {
        scrubbing = true
        hider?.invalidate()
    }

    @objc private func scrubMoved() {
        guard let player else { return }
        labels(Double(slider.value), player.length)
    }

    @objc private func scrubEnded() {
        guard scrubbing else { return }
        scrubbing = false
        // (Not into the film's last seconds: a thumb let go at the end of the bar ended the film at once, closed it,
        // and marked it watched with its place gone on every device.)
        let length = player?.length ?? 0
        let to = Double(slider.value)
        player?.seek(to: length > 20 ? min(to, length - 10) : to)
        hideSoon()
    }
}

extension PhoneFilmScreen: UIGestureRecognizerDelegate {
    /// A tap on a control is the control's, not one that hides them all.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !(touch.view is UIControl)
    }
}

extension PhoneFilmScreen: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        MainActor.assumeIsolated {
            if playing { player?.play() } else { player?.pause() }
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        MainActor.assumeIsolated {
            CMTimeRange(start: .zero, duration: CMTime(seconds: max(player?.length ?? 0, 1), preferredTimescale: 600))
        }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated {
            let state = player?.state
            return !(state == .playing || state == .waiting)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                                completion completionHandler: @escaping () -> Void) {
        let seconds = skipInterval.seconds
        MainActor.assumeIsolated {
            if seconds.isFinite { step(seconds) }
        }
        completionHandler()
    }
}

extension PhoneFilmScreen: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated { inPicture = true }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            inPicture = false
            // Its small window closed with the app still put away: the film stops, its picture nowhere to be seen.
            if UIApplication.shared.applicationState == .background {
                player?.pause()
                onPictureClosed?()
            }
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated {
            inPicture = false
            // (It never started, with the app already put away: the film stops, as when its small window is closed.)
            if UIApplication.shared.applicationState == .background { player?.pause() }
        }
    }

    /// Brought back from its small window: the screen is still up under it.
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}

private extension UIButton {
    /// Its menu is open, or it's being pressed.
    var isHeld: Bool { isHighlighted || isTracking }
}
#endif
