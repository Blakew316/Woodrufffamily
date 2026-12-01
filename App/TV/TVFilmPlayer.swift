import UIKit
import AVFoundation
import FilmHeights
import MediaPlayer
import os
import WoodruffKit

/// A Drive film played on this Apple TV by the app's own player (`FilmPlayer`) on its own screen (`FilmScreen`),
/// in place of Apple's player (`NativePlayer`).
///
/// Apple's player can't play a film whose sound and picture are stored far apart: it hops between the two some
/// hundreds of times a second and stops every twenty seconds or so. The app's own player reads each track straight
/// on, as the Android TVs' player does. It has the films Apple's player has been seen hopping on (`TVHandOff`
/// remembers them), and every Drive film when Settings → Watch says so. A film it can't open goes to Apple's
/// player, which says why if it can't either.
///
/// Around the film it does what `NativePlayer` does: where it was left off, the TV's picture mode waited for,
/// where it got to kept every ten seconds, Next Episode, closing at the end, and how it went for the Macs' log.
@MainActor
final class OwnPlayer {
    static let shared = OwnPlayer()

    /// Settings → Watch on Apple TV: every Drive film plays in the app's own player, not only the ones Apple's
    /// player stutters on.
    static let everyKey = "watch.ownPlayerEvery"
    /// On unless it's been switched off in Settings (the owner's choice, build 635): with it off, only the films
    /// Apple's player stutters on play here.
    static var forEvery: Bool { UserDefaults.standard.object(forKey: everyKey) as? Bool ?? true }

    /// Films the app's own player couldn't open since the app started: Apple's player has them.
    private static var gaveUp: Set<String> = []
    /// When each film was last opened again by itself after the device ran out of room (`failed`).
    private static var openedAgain: [String: Date] = [:]
    static func hasGivenUp(on key: String) -> Bool { gaveUp.contains(key) }
    /// The sound track and the subtitles chosen in a film that's being opened again by itself (`openAgain`), for the
    /// film it opens as: it came back on the file's first sound track with no subtitles, mid-film, nothing said.
    /// The very tracks, with their languages: by language alone, the second of two tracks in one language (a film
    /// and its commentary, two mixes) came back as the first.
    private static var carried: (key: String, choices: PhonePlayback.Choices)?

    /// Whether [play] is one for the app's own player.
    static func plays(_ play: PhonePlay) -> Bool {
        guard case .drive = play.source, !gaveUp.contains(play.key) else { return false }
        return forEvery || TVHandOff.knows(play.key)
    }

    /// Plays [play] on this Apple TV: in the app's own player when it's one of its films, else in Apple's. Whichever
    /// was showing a film closes first.
    static func start(_ play: PhonePlay) {
        if plays(play) {
            NativePlayer.shared.closeForAnother(for: play)
            shared.present(play)
        } else {
            shared.closeForAnother(for: play)
            NativePlayer.shared.present(play)
        }
    }

    /// A film's screen is up.
    var isOpen: Bool { screen?.presentingViewController != nil }

    private var screen: FilmScreen?
    private var player: FilmPlayer?
    private var stream: DriveStream?
    private var index: FilmIndex.Opened?
    private var current: PhonePlay?
    private var ticker: Timer?
    /// The film's first fifteen seconds watched for the TV changing its picture mode again (`holdThroughSwitch`).
    private var settle: Timer?
    private var heldForSwitch = false
    private var settledSince: Date?
    private var opening: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    /// The film let go of to be opened again by itself a moment later (`openAgain`), and its key.
    private var reopening: Task<Void, Never>?
    private var reopeningKey: String?
    /// The film has been told to play; it has played (its first frame moved).
    private var begun = false
    private var started = false
    /// The film has moved from where it was started here: only then is where it got to kept (`report`).
    private var leftStart = false
    /// The place last kept for this film (`report`): the same place isn't stamped again as the family's newest.
    private var reported: Double?
    private var ticks = 0
    /// A film whose sound comes out with overhead channels (TrueHD Atmos, DTS:X): the Apple TV's HDMI output is
    /// kept in Dolby Atmos while it plays, which is the only way overhead channels travel to the sound system.
    private lazy var heightsKeeper = HeightsOutputKeeper()
    private var heightsFollowed = false
    /// The sound session was told this film's sound is multichannel (sound the app decodes itself).
    private var saidMultichannel = false
    private var checkedIndex = false
    /// Where the film was at the last look, and for how many looks running it has stood still while it should have
    /// been moving (`tick`).
    private var lastTime = 0.0
    private var stoodStill = 0
    /// How many times the engine had found its sound's clock stopped when the film last moved (`tick`).
    private var clockStopsAtMove = 0
    /// Why it can't go on has been said.
    private var said = false
    private var nextUp: PlayAction?
    private var switchWait: Double?
    private var indexTook = 0.0
    private var presentAttempts = 0
    private var memoryWarnings = 0
    private var watches: [NSObjectProtocol] = []
    private var commands: [(command: MPRemoteCommand, target: Any)] = []
    private var artwork: MPMediaItemArtwork?
    /// The tick the film began playing at, and whether its sound's pieces have been reported yet (`tick`).
    private var startedTick = 0
    private var soundSaid = false
    /// What Apple's renderer said of the picture's frames at the last look, and whether the two-minute line is out.
    private var frames: String?
    private var framesSaid = false
    /// How many pictures a second the TV showed at the last look while the film played (a change is said in the log).
    private var screenRateSeen: Int?
    /// The picture's layouts tried in turn as the film starts (`FilmScreen.PictureWay`), twelve seconds each from
    /// eight seconds in, by what Apple's renderer counts in each; the best is kept for the rest of the film.
    private var trialWays: [FilmScreen.PictureWay] = []
    private var trialResults: [(way: FilmScreen.PictureWay, frames: Int, dropped: Int, straight: Int)] = []
    private var trialMark: (frames: Int, dropped: Int, straight: Int)?
    private var trialDone = true
    /// Every ten seconds for the film's first three minutes: frames dropped, the Apple TV's heat, how busy this app
    /// was and the memory left, said in one line at three minutes (`noteLooks`).
    private var looks: [String] = []
    private var lookMark: (frames: Int, dropped: Int, cpu: Double, at: Date)?
    /// What Apple's renderer had counted at the last ten-second check, and the times this film's picture went to a
    /// display layer made again while it played (`freshLayer`).
    private var dropMark: (frames: Int, dropped: Int)?
    private var freshLayers = 0
    private static let freshLayersMost = 3
    /// The sound session's work, one thing after another and never on the main thread (activating can take a moment).
    private static let soundQueue = DispatchQueue(label: "woodruff.film-sound", qos: .userInitiated)

    /// The film check's line (`PhoneFilmCheck`): where the film is and how the player and its stream stand.
    var checkLine: String? {
        guard let play = current else { return nil }
        guard let player else { return "the app’s own player: opening \(play.title)" }
        let n = player.notes
        return "the app’s own player at \(PhonePlayback.clock(player.time)) of \(PhonePlayback.clock(player.length)) (\(player.state)), "
            + "\(n.waits) stops to wait (\(String(format: "%.1f", n.waited)) s), decoders started afresh \(n.mended) times, "
            + "its sound’s clock found stopped \(n.clockStops) times; stream: \(stream?.askedNow() ?? "none")"
    }

    /// Something the film check does to the film, as someone watching would. False when no film is open here.
    func checkDo(_ what: String, _ value: Double?) -> Bool {
        guard current != nil else { return false }
        guard let player else { return true }
        switch what {
        case "seek": if let value { player.seek(to: value) }
        case "pause": player.pause()
        case "play": player.play()
        default: break
        }
        return true
    }

    // MARK: Starting

    func present(_ play: PhonePlay) {
        guard case .drive(let id) = play.source else {
            NativePlayer.shared.present(play)
            return
        }
        // (The TV is left in the film before's picture mode: this one asks for its own.)
        closeForAnother(keepDisplay: true, for: play)
        // Camera tiles no page shows any more let go now: their pictures came down the same connection.
        CameraStreams.shared.filmStarting()
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .moviePlayback)
        // How many channels go out, and how a film mixed for six speakers is fitted to what's connected, is the
        // Apple TV's to decide: no number of output channels is asked for (build 626 asked for the film's six, the
        // Apple TV's output went to 32 channels and the film sounded wrong). Whether the film's sound is surround is
        // said once it's open (`followSound`).
        // Activating can take a moment; not on the main thread, where the screen is being shown.
        Self.soundQueue.async { try? audio.setActive(true) }

        let stream = DriveStream(fileID: id, name: play.title)
        let screen = FilmScreen()
        screen.modalPresentationStyle = .fullScreen
        screen.card = Self.card(play)
        screen.onGone = { [weak self, weak screen] in
            guard let self, let screen, self.screen === screen else { return }
            self.finish()
        }
        screen.onNext = { [weak self] in self?.playNext() }
        self.screen = screen
        self.stream = stream
        current = play
        begun = false
        started = false
        leftStart = false
        reported = nil
        ticks = 0
        startedTick = 0
        soundSaid = false
        frames = nil
        framesSaid = false
        screenRateSeen = nil
        trialWays = FilmScreen.PictureWay.allCases
        trialResults = []
        trialMark = nil
        // The layouts' trial is off: every way dropped the same (it wasn't what was over the picture), and a display
        // layer made again starts the renderer's counts it scored by over.
        trialDone = true
        looks = []
        lookMark = nil
        dropMark = nil
        freshLayers = 0
        checkedIndex = false
        lastTime = 0
        stoodStill = 0
        clockStopsAtMove = 0
        said = false
        nextUp = nil
        switchWait = nil
        indexTook = 0
        presentAttempts = 0
        memoryWarnings = 0
        artwork = nil
        PlayCrumb.note(play.title, "opening", detail: PlayCrumb.memoryLeft)
        if let art = play.art { poster(art, on: screen, play: play) }
        details(play, on: screen)
        watch()
        show(screen, tries: 0)
        opening = Task { @MainActor [weak self] in
            await self?.open(play, id: id, stream: stream, screen: screen)
        }
        watchdog = Task { @MainActor [weak self] in
            // Until it's playing, or said why not. Seconds it spends stopped don't count: a film paused while it was
            // still coming was closed half a minute in, saying it hadn't started and to check the connection.
            var waited = 0
            while true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.current?.id == play.id, !self.started, !self.said else { return }
                if self.player?.state != .paused { waited += 1 }
                if waited >= PhonePlayback.startLimit {
                    self.failed(self.slowerThanFilm() ?? PhonePlayback.tooSlow)
                    return
                }
            }
        }
    }

    /// The film's index (kept on this Apple TV, or read from Google and kept), then the film from where it was
    /// left off: fetched while the TV changes its picture mode, playing once it has.
    private func open(_ play: PhonePlay, id: String, stream: DriveStream, screen: FilmScreen) async {
        let began = Date()
        do {
            // DTS and Dolby TrueHD sound: the app's own decoder, for the index and the player to ask for.
            TVFilmSound.install()
            let index = try await FilmIndex.open(stream, id: id)
            // (Nor once it's been said that it didn't start in time: it went on opening under that alert, the TV
            // changing its picture mode behind it, or Apple's player opening over it.)
            guard current?.id == play.id, self.screen === screen, !said else { return }
            let player = FilmPlayer(asset: index.asset, bytes: stream)
            if PhoneFilmCheck.on, PhoneFilmCheck.mute { player.mute(true) }
            try await player.open()
            guard current?.id == play.id, self.screen === screen, !said else {
                player.close()
                return
            }
            self.index = index
            self.player = player
            indexTook = Date().timeIntervalSince(began)
            // Surround sound is said to be surround before the film starts (`followSound`).
            followSound(player, title: play.title)
            // The sound's timing the family set on this Apple TV (Audio → Sound Timing), for every film.
            player.soundTiming(Double(FilmScreen.soundTiming) / 1000)
            screen.attach(player)
            // What was chosen in this film before it was opened again by itself: the very tracks where the film still
            // has them, else the first in their languages (`PhonePlayback.take`).
            if let carried = Self.carried, carried.key == play.key {
                PhonePlayback.take(carried.choices, in: player)
            }
            Self.carried = nil
            player.seek(to: play.start > 5 ? play.start : 0)
            let waited = await screen.matchDisplay(to: player.film.picture)
            // (Not once it's been said that it didn't start in time: it played on under that alert.)
            guard current?.id == play.id, self.screen === screen, !said else { return }
            switchWait = waited
            // The picture's display layer made again now that the TV shows the film's mode: the one it had its first
            // frames in (under the menus' 60) went on timing them for that, and about one frame in ten was never shown
            // all through the film. (Emptying that layer and giving it the film again didn't change it.)
            screen.renewPictureLayer()
            noteFormats(player.film, play, matches: screen.matchesContent, screenRate: screen.screenRate)
            screenRateSeen = screen.screenRate
            // Match Content off in the Apple TV's Settings: a film made at 24 frames a second shows on the menus' 60,
            // its frames held for two refreshes and three by turns (judder, all the way through, whatever the app
            // does), and an app can't turn it on. Said on the screen, once a day.
            if screen.matchesContent == false, let fps = player.film.picture?.framesASecond, fps > 1, let rate = screen.screenRate,
               rate > 0, abs(Double(rate) / Double(fps) - (Double(rate) / Double(fps)).rounded()) > 0.02 {
                screen.showNote("For smooth films, turn on Match Frame Rate and Match Dynamic Range in the Apple TV’s Settings > Video and Audio > Match Content.",
                                for: 10, once: "matchContent")
            }
            // Not with the app put away while it was opening (Home pressed while the TV changed its mode): it played on
            // unseen, or started by itself as the app came back. It's there, stopped, when the app comes back.
            screen.toldToPlay = true
            if screen.away || UIApplication.shared.applicationState == .background {
                screen.left()
            } else if screen.leftBeforePlay {
                // Put away while it opened and back already (the app was suspended part-way, and came back before
                // this): stopped all the same, with the controls up, unless Play has been pressed since.
                if player.state == .paused {
                    screen.left()
                    screen.cameBack()
                }
            } else {
                player.play()
            }
            // The TV changing its picture mode again in the film's first fifteen seconds (its second step, to Dolby
            // Vision, after the rate): the film holds on its picture until the TV is done, so none of it plays unseen.
            let began = Date()
            heldForSwitch = false
            settledSince = nil
            settle?.invalidate()
            settle = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self, let player = self.player, let screen = self.screen, self.current?.id == play.id,
                          Date().timeIntervalSince(began) < 15 || self.heldForSwitch else {
                        timer.invalidate()
                        return
                    }
                    self.holdThroughSwitch(player, screen: screen, title: play.title, at: Date().timeIntervalSince(began))
                }
            }
            begun = true
            commandsOn()
            ticker?.invalidate()
            ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        } catch {
            guard current?.id == play.id, self.screen === screen, !said else { return }
            // Saved over in Drive since its start was fetched ahead: opened again on a new stream (`reopenSavedOver`),
            // not handed to Apple's player or said to be one that can't be played.
            if reopenSavedOver(play) { return }
            // A picture this Apple TV can't show: said, rather than handed to Apple's player, which can't show it either
            // (it played the sound over a black screen).
            if case FilmPlayer.Failure.cantShow(let kind)? = error as? FilmPlayer.Failure {
                let words = "This Apple TV can’t show this film’s picture (\(FilmPictureFormat.name(kind))). Play it on a TV instead."
                Task { @MainActor [weak self, weak screen] in
                    // Said once the screen is up: an alert put up while it's still coming is refused without a word.
                    for _ in 0..<50 {
                        guard let screen, screen.presentingViewController == nil || screen.isBeingPresented else { break }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                    guard let self, let screen, self.current?.id == play.id, self.screen === screen else { return }
                    self.failed(words)
                }
                return
            }
            // The connection or Google failed while the film was being read (the Wi‑Fi dropped for a moment, Google
            // busy or refusing it): said on the film's screen, and Play tries again here. It was handed to Apple's
            // player for the rest of the session, as if the file couldn't be read, where a film with only DTS or
            // TrueHD sound played in silence.
            if stream.recentFailure != nil || stream.refusalNow() != nil || error is URLError {
                let words = why(error)
                Task { @MainActor [weak self, weak screen] in
                    for _ in 0..<50 {
                        guard let screen, screen.presentingViewController == nil || screen.isBeingPresented else { break }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                    guard let self, let screen, self.current?.id == play.id, self.screen === screen else { return }
                    self.failed(words)
                }
                return
            }
            giveToApple(play, error)
        }
    }

    /// The app's own player can't open this film (it isn't a kind Apple's reader knows, or none of its picture or
    /// sound can be played here, or Google wouldn't send it): Apple's player has it from now on, and says why if it
    /// can't play it either.
    private func giveToApple(_ play: PhonePlay, _ error: Error) {
        Self.gaveUp.insert(play.key)
        let ns = error as NSError
        Diagnostics.shared.notePlayback("\(play.title): the app’s own player couldn’t open it (\(ns.domain) \(ns.code)); Apple’s player has it")
        closeForAnother(for: play)
        NativePlayer.shared.present(play)
    }

    /// Closes the film showing here, without a word (another player, or another film, takes over). [keepDisplay]: the
    /// next is one of this player's own, so the TV stays in the film's picture mode for it (`FilmScreen.keepsDisplay`).
    /// [next]: what's shown instead; the same film goes on there (handed over, or opened again), so it hasn't stopped
    /// (`DriveLibrary.playStopped`).
    func closeForAnother(keepDisplay: Bool = false, for next: PhonePlay? = nil) {
        // (A film waiting to be opened again by itself isn't, once another takes over. The TV was left in its picture
        // mode for it: given back unless the next is one of this player's own, which asks for its own. Kept, a camera
        // pill's window asked for the old film's mode over Apple's player's film, and over the menus after it.)
        if reopening != nil, !keepDisplay { FilmScreen.giveBackDisplay() }
        // (Let go of as a film that goes on, `openAgain`, it has stopped after all, unless it's the one shown instead:
        // a jump into its credits counts as closed there.)
        if reopening != nil, next?.key != reopeningKey { DriveLibrary.shared.playStopped() }
        reopening?.cancel()
        reopening = nil
        let old = screen
        old?.onGone = nil
        old?.keepsDisplay = keepDisplay
        finish(handedOn: next != nil && next?.key == current?.key)
        old?.closeQuietly()
    }

    /// Shows the screen once what it goes over is still: the title's page that asked has closed (presenting while
    /// it's closing does nothing, and the film would never show).
    private func show(_ c: FilmScreen, tries: Int) {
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

    // MARK: What the film is

    /// What the screen says about [play] in words, from what's kept here.
    private static func card(_ play: PhonePlay) -> FilmCard {
        guard let info = DriveLibrary.shared.playerInfo(play.key) else { return FilmCard(title: play.title) }
        var facts: [String] = []
        if let year = info.year { facts.append(String(year)) }
        if !info.genres.isEmpty { facts.append(info.genres.prefix(2).joined(separator: ", ")) }
        return FilmCard(title: info.title, line: info.subtitle, facts: facts.isEmpty ? nil : facts.joined(separator: " · "), story: info.story)
    }

    /// An episode's own story, and the episode after it (for Next Episode), once they've been looked up.
    private func details(_ play: PhonePlay, on screen: FilmScreen) {
        Task { @MainActor [weak self, weak screen] in
            let more = await DriveLibrary.shared.playerDetails(play.key)
            guard let self, let screen, self.current?.id == play.id, self.screen === screen else { return }
            if let story = more.story, !story.isEmpty { screen.card.story = story }
            self.nextUp = more.next
        }
    }

    /// The title's picture behind the spinner until the first frame shows, in Info, and in Now Playing.
    private func poster(_ url: URL, on screen: FilmScreen, play: PhonePlay) {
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

    /// The sound session told the film's sound is multichannel while the track playing is mixed for more than two
    /// speakers (5.1 and 7.1 that Apple decodes, as well as the DTS and TrueHD the app decodes itself), and not
    /// otherwise. Without it an app's sound reaches the Apple TV as two channels: The Master's 5.1 (AAC) went out as
    /// stereo, and a receiver fed Dolby Digital 5.1 by the Apple TV got only the front pair. Only that is said: no number
    /// of output channels is asked for (build 626 asked for six, and the output went to 32 and sounded wrong).
    private func followSound(_ player: FilmPlayer, title: String) {
        let film = player.film
        guard let chosen = film.sounds.first(where: { $0.id == film.sound }) else { return }
        let surround = chosen.channels > 2 || chosen.decodedHere
        guard surround != saidMultichannel else { return }
        saidMultichannel = surround
        Self.soundQueue.async { try? AVAudioSession.sharedInstance().setSupportsMultichannelContent(surround) }
        Diagnostics.shared.notePlayback("\(title): its sound (\(chosen.codec), \(chosen.channels) channels) goes to the Apple TV as \(surround ? "surround" : "two channels")")
    }

    /// What the sound is going out through and in how many channels, for the Macs' log. Read only (`followSound` says
    /// whether it's surround). Said once the film is playing, when the output has settled on it.
    private func noteOutput(_ play: PhonePlay) {
        let title = play.title
        Self.soundQueue.async {
            let audio = AVAudioSession.sharedInstance()
            let outputs = audio.currentRoute.outputs.map { "\($0.portType.rawValue) (\($0.channels?.count ?? 0) channels)" }
            let through = outputs.isEmpty ? "no output" : outputs.joined(separator: ", ")
            let line = "\(title): its sound goes out through \(through); the output has \(audio.outputNumberOfChannels) channels of up to \(audio.maximumOutputNumberOfChannels)"
            Task { @MainActor in Diagnostics.shared.notePlayback(line) }
        }
    }

    /// The film's picture and sound, for the Macs' log.
    private func noteFormats(_ film: FilmPlayer.Film, _ play: PhonePlay, matches: Bool?, screenRate: Int? = nil) {
        var words: [String] = []
        if let p = film.picture {
            var line = "picture \(p.codec) \(p.width)×\(p.height)"
            if let marked = p.markedAs { line += " (marked \(marked) in the file)" }
            if let hardware = p.hardware {
                line += hardware ? ", Apple’s hardware decoder takes it" : ", Apple’s hardware decoder doesn’t take it (decoded in software)"
            }
            if p.framesASecond > 0 { line += String(format: " %.3f fps", p.framesASecond) }
            line += PhonePlayback.dynamicRange(p.format)
            words.append(line)
        }
        for s in film.sounds {
            words.append("sound \(s.codec) \(s.channels) channels" + (s.playable ? (s.decodedHere ? ", decoded here" : "") : ", can’t be played here")
                + (s.id == film.sound ? ", playing" : ""))
        }
        if !film.words.isEmpty { words.append(film.words.count == 1 ? "1 subtitle track" : "\(film.words.count) subtitle tracks") }
        let hdr = AVPlayer.eligibleForHDRPlayback ? "HDR can be shown here" : "HDR can’t be shown here"
        let also = matches == nil ? "" : matches == true ? "; the Apple TV matches the film’s picture mode"
            : "; the Apple TV keeps its own picture mode (Match Content is off)"
        // How often the TV shows a new picture now, once its mode has changed for the film: a 24-frame film on a TV at
        // 60 shows some pictures three times and some twice, which looks like a small stutter when the camera moves.
        let shown = screenRate.map { "; the TV shows \($0) pictures a second" } ?? ""
        Diagnostics.shared.notePlayback("\(play.title), the app’s own player: " + words.joined(separator: "; ") + "; \(hdr)\(also)\(shown)")
        // Once after the app starts: whether this build decodes DTS and Dolby TrueHD (`TVFilmSound`).
        if !Self.saidDecoder {
            Self.saidDecoder = true
            Diagnostics.shared.notePlayback("The app’s own player: " + TVFilmSound.said)
        }
    }

    private static var saidDecoder = false

    /// How the film's sound is being decoded by the app's own decoder, for the log; nil when Apple's decodes it.
    private static func decodedWords(_ n: FilmPlayer.Notes) -> String? {
        guard let kind = n.decodedKind else { return nil }
        var words = "its \(kind) sound is decoded here: \(n.decodedPackets) packets"
        words += n.decodedLost > 0 ? " (\(n.decodedLost) gave nothing)" : ""
        words += n.decodedFrames == 0 ? ", no sound has come of them"
            : n.decodedChannels == 12 ? ", 7.1 with four overhead channels at \(n.decodedRate)"
            : ", \(n.decodedChannels) channels at \(n.decodedRate)"
        if n.decodingGaveUp { words += "; a track nothing came of was given up on" }
        return words
    }

    // MARK: While it plays

    private func tick() {
        guard let player, let play = current, let screen else { return }
        ticks += 1
        let state = player.state
        if state == .playing, !started {
            started = true
            startedTick = ticks
            noteOutput(play)
        }
        // Another sound track chosen (the sound menu): the session told whether it's surround.
        followSound(player, title: play.title)
        // Its sound has overhead channels: the output is kept in Atmos from here on.
        if !heightsFollowed, player.notes.decodedChannels == 12 {
            heightsFollowed = true
            heightsKeeper.follow { [weak self] in
                guard let player = self?.player, self?.current != nil else { return nil }
                let state = player.state
                // Only while the track playing is one the app decodes with its overhead channels: with another chosen
                // in the Audio menu (a commentary, a 5.1 mix), the output was kept in Atmos all the same, and a sound
                // system then showed Atmos for sound with none and left its own upmix off.
                let film = player.film
                let decodedHere = film.sounds.first { $0.id == film.sound }?.decodedHere ?? false
                return (state == .playing || state == .waiting) && decodedHere && player.notes.decodedChannels == 12
            }
            Diagnostics.shared.notePlayback("\(play.title): its sound is played with overhead channels; the output is kept in Dolby Atmos while it plays")
        } else if heightsFollowed {
            heightsKeeper.refresh()
        }
        // Twenty seconds in: how the film's sound is coming (said once, so it's in the Macs' log while it still plays).
        if started, !soundSaid, ticks - startedTick >= 20 {
            soundSaid = true
            let n = player.notes
            let decoded = Self.decodedWords(n).map { "; " + $0 } ?? (n.decodingGaveUp ? "; a sound track the app’s decoder could make nothing of was given up on" : "")
            Diagnostics.shared.notePlayback((n.joined > 0
                ? String(format: "%@: 20 s in, %ld pieces of its sound were set end to end (up to %.2f ms out)", play.title, n.joined, n.joinedBy * 1000)
                : "\(play.title): 20 s in, every piece of its sound met the one before") + decoded)
        }
        // How the picture is coming: what Apple's renderer says of its frames every half minute (for the summary), and
        // two minutes in, a line of its own (so it's in the Macs' log while the film still plays).
        if started, player.film.picture != nil, (ticks - startedTick) % 30 == 0 {
            let title = play.title, say = !framesSaid && ticks - startedTick >= 120
            if say { framesSaid = true }
            player.pictureFrames { [weak self] words in
                Task { @MainActor in
                    guard let self, self.current?.id == play.id else { return }
                    if let words { self.frames = words }
                    if say, let player = self.player {
                        Diagnostics.shared.notePlayback("\(title): 2 minutes in, " + self.pictureWords(player.notes))
                    }
                }
            }
        }
        // The picture's layouts tried in turn, from eight seconds in.
        if started, !trialDone, player.film.picture != nil {
            let at = ticks - startedTick
            if at >= 8, (at - 8) % 12 == 0 {
                let title = play.title
                player.pictureCounts { [weak self] counts in
                    Task { @MainActor in
                        guard let self, self.current?.id == play.id, let screen = self.screen, !self.trialDone else { return }
                        self.trialStepped(counts, screen: screen, title: title)
                    }
                }
            }
        }
        // Every ten seconds for three minutes, a look at how the picture and the Apple TV are doing.
        if started, player.film.picture != nil, ticks - startedTick <= 180, (ticks - startedTick) % 10 == 0 {
            let title = play.title, at = ticks - startedTick
            player.pictureCounts { [weak self] counts in
                Task { @MainActor in
                    guard let self, self.current?.id == play.id, let counts else { return }
                    self.look(counts, at: at, title: title)
                }
            }
        }
        // The TV's picture mode changing while the film plays (to the menus' 60, say): said once each time.
        if started, ticks % 5 == 0, let rate = screen.screenRate, rate != screenRateSeen {
            Diagnostics.shared.notePlayback("\(play.title): \(ticks - startedTick) s in, the TV shows \(rate) pictures a second now (it was \(screenRateSeen.map(String.init) ?? "not known"))")
            screenRateSeen = rate
            // The picture's layer times frames for the mode it began in: made again for this one.
            if !heldForSwitch { freshLayer(player, screen: screen, title: play.title, why: "the TV changed its picture mode") }
        }
        // Every ten seconds: a picture still dropping frames (more than one in sixteen, none of it the controls' doing)
        // goes to a display layer made again, three times a film at most.
        if started, player.film.picture != nil, (ticks - startedTick) % 10 == 0, (ticks - startedTick) >= 10 {
            let title = play.title, at = ticks - startedTick
            player.pictureCounts { [weak self] counts in
                Task { @MainActor in
                    guard let self, self.current?.id == play.id, let counts, let player = self.player, let screen = self.screen else { return }
                    let mark = self.dropMark
                    self.dropMark = (counts.frames, counts.dropped)
                    guard let mark, counts.frames >= mark.frames, counts.dropped >= mark.dropped else { return }
                    let frames = counts.frames - mark.frames, dropped = counts.dropped - mark.dropped
                    guard frames >= 150, dropped * 16 > frames, player.state == .playing, !screen.controlsShowing, !self.heldForSwitch else { return }
                    self.freshLayer(player, screen: screen, title: title, why: "\(at) s in, it dropped \(dropped) of \(frames) frames in ten seconds")
                }
            }
        }
        if state == .ended {
            // Played to its end: the screen closes, back to the page it was started from.
            screen.close()
            return
        }
        // The film Google sends must be the one the kept index was read from. (Looked at before a failure is acted
        // on: a film saved over in Drive with a smaller one failed at its first read, before this was reached, and
        // was opened again from the same old index at every Play.)
        if !checkedIndex, let index, let stream, stream.sizeNow() != nil {
            checkedIndex = true
            if !FilmIndex.stillRight(index, stream), case .drive(let id) = play.source {
                Diagnostics.shared.notePlayback("\(play.title): the film has changed since its index was kept; read again")
                FilmIndex.forget(id)
                var again = play
                again.start = player.time
                present(again)
                return
            }
        }
        if state == .failed, !said {
            if reopenSavedOver(play) { return }
            failed(why(player.failure))
            return
        }
        // The device had no room for something, as the film's stream heard it (a piece that couldn't be fetched for
        // want of room): let go of and opened again now, as `failed` does, without waiting for the player to fail.
        if started, !said, PlayCrumb.outOfRoom(stream?.recentFailure), openAgain(play, why: "out of room", emptying: true) { return }
        // A film that should be moving and isn't, with nothing said: playing with its time standing still for ten
        // seconds, or waiting half a minute with nothing owed to it by the stream (the connection isn't what it
        // waits for). Nothing is known to leave it so; if something does, it doesn't stay so: it's let go of and
        // opened again from where it is, as a film the device had no room for is (`failed`). Not while it's held for
        // the TV's picture mode, nor with the app put away.
        let time = player.time
        let moved = abs(time - lastTime) >= 0.05
        let clockStops = player.notes.clockStops
        if moved { clockStopsAtMove = clockStops }
        let idle = state == .waiting && stream?.owingNow() == false && stream?.recentFailure == nil
        if started, !said, !heldForSwitch, UIApplication.shared.applicationState == .active, state == .playing || idle,
           !moved {
            stoodStill += 1
        } else {
            stoodStill = 0
        }
        lastTime = time
        // The engine has found its sound's clock stopped since the film last moved, and is starting it again itself
        // with more patience each time (`FilmPlayer.watchSoundClock`: an output slow to start, speakers over the
        // network, a headset): left to that for as long as three of its tries take (4, 8 and 16 seconds). Opened
        // again at ten seconds, the new engine began with its shortest patience again, and such an output never got
        // the film started (opened again once, then closed with words).
        let limit = state == .playing ? (clockStops > clockStopsAtMove ? 35 : 10) : 30
        if stoodStill >= limit {
            stoodStill = 0
            let what = state == .playing ? "stood still while playing" : "waited with nothing to wait for"
            Diagnostics.shared.notePlayback("\(play.title), the app’s own player: \(what) at \(PhonePlayback.clock(time)) [\(PlayCrumb.resources)]")
            if !openAgain(play, why: what, emptying: false) { failed(PhonePlayback.frozen) }
            return
        }
        offerNext()
        if ticks % 10 == 0 {
            report()
            crumb()
        }
        if ticks % 5 == 0 { nowPlaying() }
    }

    /// Next Episode over the picture for the last part of an episode, when the library knows the one after it: its
    /// last twentieth, three minutes at most.
    private func offerNext() {
        guard let player, let screen else { return }
        var near = false
        let length = player.length
        if nextUp != nil, started, length > 0 {
            let left = length - player.time
            near = left > 0 && left <= min(length * 0.05, 180)
        }
        screen.offerNext(near)
    }

    private func playNext() {
        guard let next = nextUp, let play = PhonePlayback.play(next, fleet: Fleet.shared) else { return }
        // Asked once (a second press while it closes starts nothing more).
        nextUp = nil
        // With the family's latest place for it, as Play has (`PlayRouter.start`): this Apple TV's own can be minutes
        // behind another device's, and ten seconds in it was kept as the family's newest, over that one.
        Task { @MainActor in
            OwnPlayer.start(play)
            PhonePlayback.catchUp(play, fromStart: false)
        }
    }

    /// Another device had got to [seconds] in the film just started here (`PhonePlayback.catchUp`): moved there, if
    /// it's this film and still where it was started.
    func catchUp(_ play: PhonePlay, to seconds: Double) -> PhonePlayback.CaughtUp {
        guard let opened = current, opened.id == play.id else { return .no }
        // (Still being opened, or not playing yet: asked again in a moment.)
        guard let player, started else { return .opening }
        // (Its first seek has landed by the time it has played: one before its start was put there by someone. Not
        // a film left off in its first five seconds, which `open` starts from the beginning: that one is before
        // its start by itself, and is asked again once it has played up to it.)
        if let not = PhonePlayback.awayFromStart(play, now: player.time, placed: opened.start > 5) { return not }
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
        // every ten seconds, over wherever another device had got to with it since.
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

    /// Memory warnings (less of the film is kept), and the app put away: the film stops once the app is off screen
    /// (not as Home is pressed, which froze the picture for the second the Apple TV takes to leave), and is there,
    /// stopped, when the app comes back.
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
            // Where it got to, kept now (the last report could be ten seconds old, and an update may close the app).
            // With a film open here, shared with the family's other devices too: only written, it was gone on with
            // on another device from where the last sharing had it, minutes back.
            MainActor.assumeIsolated {
                // A film held for the TV's picture mode stays stopped: the hold's end started it again, unseen or as
                // the app came back (`holdThroughSwitch`).
                self?.heldForSwitch = false
                self?.settledSince = nil
                self?.report()
                if self?.current != nil {
                    PhonePlayback.shareAsPutAway()
                } else {
                    DriveLibrary.shared.flush()
                }
                self?.screen?.left()
            }
        })
        watches.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screen?.cameBack() }
        })
    }

    // MARK: Saying why not

    private func why(_ error: Error?) -> String {
        guard let play = current else { return PhonePlayback.tooSlow }
        return stream?.refusalNow() ?? PhonePlayback.failure(stream?.recentFailure ?? error, play)
    }

    /// Said instead of "it didn't start" when the connection brings the film slower than it plays.
    private func slowerThanFilm() -> String? {
        guard let stream, let size = stream.sizeNow(), let length = player?.length, length > 60 else { return nil }
        let fastest = stream.fastestNow(), needs = Double(size) * 8 / length / 1_000_000
        guard fastest > 0, fastest < needs * 0.95 else { return nil }
        return String(format: "This film needs about %.0f megabits a second, and the connection here is giving about %.0f, so it can’t keep up.", needs, fastest)
    }

    private func failed(_ words: String) {
        guard let screen, let play = current, !said else { return }
        said = true
        player?.pause()
        // With where each error is from and what the app holds of the device, so the Macs' log says what ran out.
        let playerError = player?.failure, streamError = stream?.recentFailure
        Diagnostics.shared.notePlayback("\(play.title), the app’s own player: couldn’t go on: \(words) [the player: \(PlayCrumb.trail(playerError)); the stream: \(PlayCrumb.trail(streamError)); \(PlayCrumb.resources)]")
        // The device had no room for something ("Cannot allocate memory"), which isn't the film's doing: everything the
        // film held is let go and it's opened again from where it stopped, by itself, instead of stopping with words
        // on the screen. Not more than once in five minutes for a film: a second time so soon is said.
        let noRoom = PlayCrumb.outOfRoom(playerError) || PlayCrumb.outOfRoom(streamError)
        // The same for any other trouble that is this player's own with the film (a decoder that gave up after being
        // started afresh six times, a frame that couldn't be made), not the connection's or Google's: opening it
        // again puts that right, as it does on an iPhone, where the film was closed with words here.
        let ownTrouble = playerError != nil && streamError == nil && stream?.refusalNow() == nil
            && !(playerError is URLError) && !(playerError is GoogleDrive.Failure)
        if noRoom || ownTrouble, openAgain(play, why: noRoom ? "out of room" : "couldn’t go on", emptying: noRoom) { return }
        // Google's daily limit: whether it's this film alone or every film is found out first, and said.
        if stream?.overLimitNow() == true, case .drive(let id) = play.source {
            Task { @MainActor [weak self, weak screen] in
                let answer = await PhonePlayback.limitAnswer(for: id)
                guard let self, let screen, self.current?.id == play.id else { return }
                if case .said(let text) = answer {
                    screen.fail(PhonePlayback.limitTitle, text)
                } else {
                    screen.fail("Can’t Play This Here", words)
                }
            }
            return
        }
        screen.fail("Can’t Play This Here", words)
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
        // (With what was chosen in it, as for a film opened again by itself: `openAgain`.)
        if let player { Self.carried = (play.key, PhonePlayback.choices(of: player, speed: 1)) }
        Diagnostics.shared.notePlayback("\(play.title), the app’s own player: saved over in Drive as it opened: opened again from \(PhonePlayback.clock(again.start))")
        present(again)
        return true
    }

    /// Lets go of everything the film held and opens it again from just before where it is, by itself. False (nothing
    /// done) when that was done for this film in the last five minutes: a second time so soon is said instead.
    /// [emptying]: the pictures the app keeps in memory are let go too (the device had no room).
    private func openAgain(_ play: PhonePlay, why: String, emptying: Bool) -> Bool {
        guard Self.openedAgain[play.key].map({ Date().timeIntervalSince($0) > 300 }) ?? true else { return false }
        Self.openedAgain[play.key] = Date()
        // Opened from the index kept on this Apple TV, and the trouble wasn't want of room: read from Google again
        // this time (a film saved over in Drive with one of the same size played from the old index, and failed the
        // same way every time).
        if !emptying, let index, index.file != nil, !index.fresh, case .drive(let id) = play.source { FilmIndex.forget(id) }
        var again = play
        again.start = max(0, (player?.time ?? play.start) - 3)
        // (The Apple TV's player has the one speed.)
        if let player { Self.carried = (play.key, PhonePlayback.choices(of: player, speed: 1)) }
        Diagnostics.shared.notePlayback("\(play.title), the app’s own player: \(why), so it’s let go of and opened again from \(Int(again.start)) s in")
        report()
        closeForAnother(keepDisplay: true, for: again)
        // Still a film on screen for the Mac Studio's updater (`PlayCrumb`), through the moment until it's open
        // again: closing it took the note away, and an update could come in between.
        PlayCrumb.note(again.title, "opening", detail: PlayCrumb.memoryLeft)
        if emptying {
            ImageStore.shared.memory.empty()
            BlurStore.empty()
        }
        // Not over a film started meanwhile (here, or in Apple's player), nor with the app put away (it opened and
        // played unseen, or as the app came back, with nobody pressing Play): with neither, the note that a film is on
        // screen goes too.
        reopening?.cancel()
        reopeningKey = again.key
        reopening = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.reopening = nil
            guard self.current == nil, !NativePlayer.shared.isOpen, UIApplication.shared.applicationState != .background else {
                if self.current == nil, !NativePlayer.shared.isOpen {
                    PlayCrumb.clear()
                    // (The TV was left in the film's picture mode for it: back to the menus'.)
                    FilmScreen.giveBackDisplay()
                    // (Let go of as a film that goes on, it has stopped after all: a jump into its credits counts as
                    // closed there, `DriveLibrary.playStopped`.)
                    DriveLibrary.shared.playStopped()
                } else if self.current == nil {
                    // Apple's player has the TV, and asks for its film's mode on the app's window: only this player's
                    // note of the old film's mode goes (`TVAlerts` gave it to its pill's window over Apple's film).
                    FilmScreen.forgetFilmCriteria()
                }
                return
            }
            OwnPlayer.start(again)
        }
        return true
    }

    // MARK: The Lock Screen's and Siri's controls

    private func nowPlaying() {
        guard let player, let play = current else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: screen?.card.title ?? play.title,
            MPMediaItemPropertyPlaybackDuration: player.length,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.time,
            MPNowPlayingInfoPropertyPlaybackRate: player.state == .playing ? 1.0 : 0.0,
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Play, Pause and a place in the film asked for from outside the remote (Siri, the iPhone's remote).
    private func commandsOn() {
        commandsOff()
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ act: @escaping @MainActor (OwnPlayer, MPRemoteCommandEvent) -> Void) {
            command.isEnabled = true
            let target = command.addTarget { [weak self] event in
                Task { @MainActor in
                    if let self { act(self, event) }
                }
                return .success
            }
            commands.append((command, target))
        }
        add(center.playCommand) { me, _ in me.screen?.remote(play: true) }
        add(center.pauseCommand) { me, _ in me.screen?.remote(play: false) }
        add(center.changePlaybackPositionCommand) { me, event in
            if let to = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime { me.screen?.go(to) }
        }
        nowPlaying()
    }

    private func commandsOff() {
        for entry in commands { entry.command.removeTarget(entry.target) }
        commands = []
    }

    // MARK: Ending

    /// How it went, for the Macs' log: how long the index and the start took, how often it stopped to wait, what it
    /// read, and what Google was asked for (what its daily limit counts).
    private func notePlayback() {
        guard let player, let play = current, let stream else { return }
        let n = player.notes
        var words = "\(play.title) via the app’s own player: index "
        words += index?.file == nil ? "read through the stream" : index?.fresh == true ? "read from Google and kept" : "kept on this Apple TV"
        words += String(format: " in %.1f s", indexTook)
        if let s = n.started { words += String(format: ", started in %.1f s", s) }
        if let w = switchWait { words += String(format: ", %.1f s for the TV’s picture mode", w) }
        words += String(format: ", %ld stops to wait (%.1f s), %ld moves", n.waits, n.waited, max(0, n.jumps - 1))
        // (Said when it happened, so a sound output that is slow to start the film's clock shows in the log.)
        if n.clockStops > 0 { words += ", its sound’s clock found stopped \(n.clockStops) time\(n.clockStops == 1 ? "" : "s")" }
        words += String(format: ", read %ld runs of picture and %ld of sound, the slowest in %.2f s", n.reads[0], n.reads[1], n.slowest)
        if n.again > 0 { words += ", \(n.again) asked again" }
        if n.mended > 0 {
            words += ", decoders started afresh \(n.mended) times (the picture’s \(n.mendedPicture), the sound’s \(n.mendedSound)"
                + (n.mendWhy.map { ": \($0)" } ?? "") + ")"
        }
        // The film's sound comes in pieces; how many didn't start exactly where the one before ended and were set end
        // to end (`FilmPlayer.joined`): a film whose sound came out broken up shows a large number here.
        words += n.joined > 0
            ? String(format: ", %ld pieces of sound set end to end (up to %.2f ms out)", n.joined, n.joinedBy * 1000)
            : ", every piece of sound met the one before"
        if let decoded = Self.decodedWords(n) {
            words += ", " + decoded
        } else if n.decodingGaveUp {
            words += ", a sound track the app’s decoder could make nothing of was given up on"
        }
        if player.film.picture != nil { words += ", " + pictureWords(n, waits: false) }
        words += ", asked Google for \(stream.askedNow())"
        if let size = stream.sizeNow(), player.length > 60 {
            words += String(format: ", the film needs %.0f Mb/s", Double(size) * 8 / player.length / 1_000_000)
        }
        Diagnostics.shared.notePlayback(words)
    }

    /// While the TV changes its picture mode early in the film: the film held still from the moment it begins, and on
    /// again from the same picture half a second after it's done (the TV showing a picture again by then).
    private func holdThroughSwitch(_ player: FilmPlayer, screen: FilmScreen, title: String, at: Double) {
        if screen.modeSwitching {
            settledSince = nil
            if !heldForSwitch, player.state == .playing || player.state == .waiting {
                heldForSwitch = true
                // (The screen first: this stop is nobody's, so the controls don't come up for it.)
                screen.beginHold()
                player.pause()
                Diagnostics.shared.notePlayback(String(format: "%@: %.1f s in, the TV began changing its picture mode again: the film held still until it was done", title, at))
            }
        } else if heldForSwitch {
            let since = settledSince ?? Date()
            settledSince = since
            if Date().timeIntervalSince(since) >= 0.5 {
                heldForSwitch = false
                settledSince = nil
                // The layer timed its frames for the mode before: made again for this one.
                screen.renewPictureLayer()
                // On again, unless Pause was pressed meanwhile or the app was put away (it's there, stopped, when the
                // app comes back: it went on playing unseen, or started by itself on the way back).
                if screen.endHold(), UIApplication.shared.applicationState != .background { player.play() }
            }
        }
    }

    /// The picture goes to a display layer made again while the film is open: the film waits a moment for its picture
    /// in the new layer (as after a move, without the controls coming up) and goes on. Three times a film at most, each
    /// said in the Macs' log with [why].
    private func freshLayer(_ player: FilmPlayer, screen: FilmScreen, title: String, why: String) {
        guard freshLayers < Self.freshLayersMost else { return }
        freshLayers += 1
        // (The new layer's counts start from nothing.)
        dropMark = nil
        screen.renewPictureLayer()
        Diagnostics.shared.notePlayback("\(title): \(why): its picture went to a display layer made again")
    }

    /// One ten-second look: frames dropped since the last, the Apple TV's heat (as tvOS says it), this app's share of
    /// one processor core meanwhile, and the memory left; at three minutes they're said in one line, with the Apple TV's
    /// model.
    private func look(_ counts: (frames: Int, dropped: Int, straight: Int), at: Int, title: String) {
        var use = rusage()
        getrusage(RUSAGE_SELF, &use)
        let cpu = Double(use.ru_utime.tv_sec + use.ru_stime.tv_sec) + Double(use.ru_utime.tv_usec + use.ru_stime.tv_usec) / 1_000_000
        let now = Date()
        if let mark = lookMark, counts.frames >= mark.frames {
            let heat: String
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: heat = "cool"
            case .fair: heat = "warm"
            case .serious: heat = "hot"
            case .critical: heat = "too hot"
            @unknown default: heat = "?"
            }
            let busy = Int(((cpu - mark.cpu) / max(0.1, now.timeIntervalSince(mark.at)) * 100).rounded())
            looks.append("\(counts.dropped - mark.dropped)/\(counts.frames - mark.frames) \(heat) \(busy)% \(os_proc_available_memory() >> 20)MB")
        }
        lookMark = (counts.frames, counts.dropped, cpu, now)
        if at >= 180, !looks.isEmpty {
            var name = utsname()
            uname(&name)
            let model = withUnsafePointer(to: &name.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
            Diagnostics.shared.notePlayback("\(title): its first three minutes on \(model), every ten seconds (frames dropped/shown, the Apple TV's heat, this app's share of a core, memory left): " + looks.joined(separator: ", "))
            looks = []
        }
    }

    /// One look at the renderer's counts in the layouts' trial: the layout just tried is scored by what it counted
    /// since the last look, and the next is put in place. The controls up, the film paused or moved: not a fair look,
    /// and the trial ends with what it has.
    private func trialStepped(_ counts: (frames: Int, dropped: Int, straight: Int)?, screen: FilmScreen, title: String) {
        guard let counts else {
            trialDone = true
            return
        }
        if let mark = trialMark, let way = trialWays.first {
            let frames = counts.frames - mark.frames
            guard frames >= 150, counts.dropped >= mark.dropped, counts.straight >= mark.straight, !screen.controlsShowing else {
                finishTrial(screen: screen, title: title, cut: true)
                return
            }
            trialResults.append((way: way, frames: frames, dropped: counts.dropped - mark.dropped, straight: counts.straight - mark.straight))
            trialWays.removeFirst()
        }
        if let next = trialWays.first {
            screen.pictureWay = next
            trialMark = counts
        } else {
            finishTrial(screen: screen, title: title, cut: false)
        }
    }

    /// The trial over: the layout whose frames went straight to the screen most, else that dropped fewest, is kept for
    /// the rest of the film, and the Macs' log says how each did.
    private func finishTrial(screen: FilmScreen, title: String, cut: Bool) {
        trialDone = true
        func share(_ n: Int, _ of: Int) -> Double { Double(n) / Double(max(1, of)) }
        guard let best = trialResults.min(by: { a, b in
            let sa = share(a.straight, a.frames), sb = share(b.straight, b.frames)
            if abs(sa - sb) > 0.05 { return sa > sb }
            return share(a.dropped, a.frames) < share(b.dropped, b.frames)
        }) else {
            screen.pictureWay = .asBefore
            return
        }
        screen.pictureWay = best.way
        let tried = trialResults.map { "\($0.way.words): \($0.dropped) of \($0.frames) dropped, \($0.straight) straight to the screen" }
        Diagnostics.shared.notePlayback("\(title): the picture laid out \(trialResults.count) ways for 12 s each\(cut ? " (cut short)" : ""): "
                                        + tried.joined(separator: "; ") + "; kept: \(best.way.words)")
    }

    /// How the picture came, for the Macs' log: its frames as Apple's renderer counts them (dropped ones are the
    /// stutter), how little of it was in hand at worst, how often it waited, and the repeated settings taken out.
    private func pictureWords(_ n: FilmPlayer.Notes, waits: Bool = true) -> String {
        var words = "the picture: " + (frames ?? "its frames not counted yet")
        if let least = n.pictureLeast {
            words += String(format: ", at least %.1f s of it in hand (under a second %ld times)", least, n.pictureThin)
        }
        if waits { words += String(format: ", %ld stops to wait (%.1f s)", n.waits, n.waited) }
        // Dropped each half minute: all at the start, or all the way through.
        if n.droppedSoFar.count > 1 {
            var each: [String] = []
            for (before, now) in zip(n.droppedSoFar, n.droppedSoFar.dropFirst()) { each.append(String(now >= before ? now - before : now)) }
            words += ", dropped each half minute: " + each.joined(separator: ", ")
        }
        if let beat = n.beat {
            words += n.beatMoved > 0
                ? String(format: ", its times put on the film’s beat of %@ (%ld of %ld frames moved, by up to %.2f ms)",
                         beat, n.beatMoved, n.beatFrames, n.beatMost * 1000)
                : ", its times on the film’s beat of \(beat) already (\(n.beatFrames) frames)"
            if n.beatRestarted > 0 { words += ", the beat begun again \(n.beatRestarted) times" }
        }
        if n.renewed > 0 { words += ", its decoder emptied and given the film again \(n.renewed) times" }
        if n.newLayers > 0 { words += ", its picture given to a display layer made again \(n.newLayers) times" }
        if n.pictureOffMost > 0 || n.pictureSteps > 0 {
            words += String(format: ", on the screen’s clock at most %.0f ms from the sound’s (set back on it %ld times)",
                            n.pictureOffMost * 1000, n.pictureSteps)
        }
        if n.setsTakenOut > 0 { words += ", the settings repeated inside \(n.setsTakenOut) frames taken out" }
        // What the frames are made of (keyframes of each kind, frames that look back past one, end-of-sequence
        // markers, Dolby Vision's own data) and what Apple's reader marked them with: why frames drop, if they do.
        if n.framesCounted > 0 {
            let names: [Int: String] = [0: "TRAIL_N", 1: "TRAIL_R", 2: "TSA_N", 3: "TSA_R", 4: "STSA_N", 5: "STSA_R", 6: "RADL_N",
                                        7: "RADL_R", 8: "RASL_N", 9: "RASL_R", 16: "BLA_W_LP", 17: "BLA_W_RADL", 18: "BLA_N_LP",
                                        19: "IDR_W_RADL", 20: "IDR_N_LP", 21: "CRA", 32: "VPS", 33: "SPS", 34: "PPS", 35: "AUD",
                                        36: "EOS", 37: "EOB", 38: "FD", 39: "SEI", 40: "SEI_SUFFIX", 62: "RPU", 63: "EL"]
            let kinds = n.pieceKinds.sorted { $0.key < $1.key }.map { "\(names[$0.key] ?? String($0.key)) ×\($0.value)" }
            words += "; its first \(n.framesCounted) frames hold " + kinds.joined(separator: ", ")
            let hints = n.hints.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key) ×\($0.value)" }
            if !hints.isEmpty { words += "; the file’s marks on them: " + hints.joined(separator: ", ") + " (handed on: keyframes only)" }
        }
        return words
    }

    /// [handedOn]: the film goes on in another player here (handed over, or opened again).
    private func finish(handedOn: Bool = false) {
        guard current != nil else { return }
        report()
        if begun { notePlayback() }
        // Queued, not waited for: the page the film closes back to froze while the whole library was written.
        DriveLibrary.shared.flush(wait: false)
        // Watch shows where it was left off at once.
        DriveLibrary.shared.playStopped(handedOn: handedOn)
        Task { await DriveLibrary.shared.sync() }
        ticker?.invalidate()
        ticker = nil
        settle?.invalidate()
        settle = nil
        heldForSwitch = false
        if heightsFollowed {
            heightsFollowed = false
            heightsKeeper.stop()
        }
        if saidMultichannel {
            saidMultichannel = false
            Self.soundQueue.async { try? AVAudioSession.sharedInstance().setSupportsMultichannelContent(false) }
        }
        opening?.cancel()
        opening = nil
        watchdog?.cancel()
        watchdog = nil
        commandsOff()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        player?.close()
        player = nil
        stream = nil
        index = nil
        current = nil
        screen = nil
        nextUp = nil
        artwork = nil
        PlayCrumb.clear()
    }
}
