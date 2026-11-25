import AppKit
import AVFoundation
import MediaPlayer
import WoodruffKit

/// A Drive film played on this Mac by the app's own player (`FilmPlayer`) in a window of its own, in place of Apple's
/// player (`MacPlayer`), as `PhoneOwnPlayer` does on an iPhone or iPad and `OwnPlayer` on an Apple TV.
///
/// Apple's player can't play a film whose sound and picture are stored far apart (it hops between the two and stops
/// every twenty seconds or so), and on an iPad it stopped for good on films stored the ordinary way. The app's own
/// player reads each track straight on from its own place.
///
/// It has the films Apple's player has handed over on this Mac (`remember`): one it was seen reading from two places
/// far apart, or one it froze or failed on with the film arriving soundly (`MacPlayer.toOwnPlayer`). Such a film goes
/// on here from where it was, and starts here from then on. A film it can't open, or can't go on with, goes back to
/// Apple's player.
@MainActor
final class MacOwnPlayer: NSObject, NSWindowDelegate {
    static let shared = MacOwnPlayer()

    /// The films to play here (their library keys), kept on this Mac.
    private static let filmsKey = "watch.twoPlaceFilms"
    /// Films it couldn't open or go on with, and when: Apple's player has each for the next ten minutes (so the two
    /// never pass a film back and forth), then it's tried here again.
    private static var gaveUp: [String: Date] = [:]
    private static let gaveUpFor: TimeInterval = 600
    /// How many times running it has given each film up without playing it in between (`start`).
    private static var gaveUpTimes: [String: Int] = [:]
    /// When each film was last opened again here by itself (`openAgainOrGive`).
    private static var openedAgain: [String: Date] = [:]

    static func hasGivenUp(on key: String) -> Bool {
        guard let at = gaveUp[key] else { return false }
        if Date().timeIntervalSince(at) < gaveUpFor { return true }
        gaveUp[key] = nil
        return false
    }

    /// Whether [key] is a film Apple's player has handed over on this Mac.
    static func knows(_ key: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: filmsKey) ?? []).contains(key)
    }

    /// [key] is one of its films from now on.
    static func remember(_ key: String) {
        var all = UserDefaults.standard.stringArray(forKey: filmsKey) ?? []
        guard !all.contains(key) else { return }
        all.append(key)
        if all.count > 400 { all.removeFirst(all.count - 400) }
        UserDefaults.standard.set(all, forKey: filmsKey)
    }

    /// [key] is no longer one of its films (the film check starts each run afresh).
    static func forget(_ key: String) {
        var all = UserDefaults.standard.stringArray(forKey: filmsKey) ?? []
        all.removeAll { $0 == key }
        UserDefaults.standard.set(all, forKey: filmsKey)
        gaveUp[key] = nil
        gaveUpTimes[key] = nil
        openedAgain[key] = nil
    }

    /// Whether [play] is one for the app's own player.
    static func plays(_ play: PhonePlay) -> Bool {
        guard case .drive = play.source, !hasGivenUp(on: play.key) else { return false }
        return knows(play.key)
    }

    /// Play pressed: plays [play] on this Mac, in the app's own player when it's one of its films, else in Apple's.
    /// A film it gave up on a moment ago gets a fresh try with each Play (not one given up twice running without
    /// playing in between: that one waits out its ten minutes).
    static func start(_ play: PhonePlay) {
        if (gaveUpTimes[play.key] ?? 0) < 2 { gaveUp[play.key] = nil }
        if plays(play) {
            shared.present(play)
        } else {
            MacPlayer.shared.present(play)
        }
    }

    /// A film handed over by Apple's player part-way (`MacPlayer.toOwnPlayer`): goes on here.
    static func handOver(_ play: PhonePlay) {
        shared.present(play)
    }

    /// A film is open in its window (Space is its own there, not the TV's: see `SpaceKey`).
    var isOpen: Bool { current != nil }

    /// The name the window's place and size are kept under: the same as Apple's player's window, so a film is where
    /// the last one was whichever player has it.
    private static let frameName = "WoodruffFilmWindow"
    private var window: NSWindow?
    private var view: MacFilmView?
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
    private var lastState: FilmPlayer.State?
    private var checkedIndex = false
    /// Where the film was at the last look, and for how many looks running it has stood still while it should have
    /// been moving (`tick`).
    private var lastTime = 0.0
    private var stoodStill = 0
    /// When the pointer last moved over the film's window (or the film opened).
    private var pointerAt = Date()
    /// Keeps the display awake while the film plays (Apple's player does that by itself; this one's picture doesn't).
    private var awake: NSObjectProtocol?
    private var commands: [(command: MPRemoteCommand, target: Any)] = []

    // MARK: Starting

    func present(_ play: PhonePlay) {
        guard case .drive(let id) = play.source else {
            MacPlayer.shared.present(play)
            return
        }
        closeForAnother()
        MacPlayer.shared.closeForAnother()

        let stream = DriveStream(fileID: id, name: play.title)
        let view = MacFilmView(frame: NSRect(x: 0, y: 0, width: 1120, height: 630))
        view.onPointer = { [weak self] in self?.pointerMoved() }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 630),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = play.title
        w.titlebarAppearsTransparent = true
        // Dark whatever the Mac's appearance: the title and the controls sit over the film.
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.contentView = view
        // The film has the keyboard from the start (Space pauses, the arrows step), without a click on it first.
        w.initialFirstResponder = view
        w.contentAspectRatio = NSSize(width: 16, height: 9)
        // (Never too small for its controls to fit.)
        w.contentMinSize = NSSize(width: 560, height: 315)
        w.collectionBehavior.insert(.fullScreenPrimary)
        w.delegate = self
        w.center()
        if !w.setFrameAutosaveName(Self.frameName) { _ = w.setFrameUsingName(Self.frameName) }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        w.makeFirstResponder(view)

        self.window = w
        self.view = view
        self.stream = stream
        current = play
        begun = false
        started = false
        leftStart = false
        ticks = 0
        said = false
        lastState = nil
        checkedIndex = false
        lastTime = 0
        stoodStill = 0
        pointerAt = Date()
        // An episode's season, listed as it starts, as Apple's player's start does (`DriveLibrary.listSeason`).
        if !MacFilmCheck.on { Task { await DriveLibrary.shared.listSeason(of: play.key) } }
        opening = Task { @MainActor [weak self] in
            await self?.open(play, id: id, stream: stream, view: view)
        }
        watchdog = Task { @MainActor [weak self] in
            // Until it's playing, or said why not. Seconds it spends paused don't count.
            var waited = 0
            while true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.current?.id == play.id, !self.started, !self.said else { return }
                if self.player?.state == .playing { return }
                if self.player?.state != .paused { waited += 1 }
                if waited >= PhonePlayback.startLimit {
                    // Not started in half a minute. Waiting on Google or the connection: said (Apple's player would
                    // wait on the same). Else Apple's player has it, rather than the film not playing at all.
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

    /// The film's index (kept on this Mac, or read from Google and kept), then the film from where it was left off.
    private func open(_ play: PhonePlay, id: String, stream: DriveStream, view: MacFilmView) async {
        do {
            let index = try await FilmIndex.open(stream, id: id)
            guard current?.id == play.id, self.view === view else { return }
            let player = FilmPlayer(asset: index.asset, bytes: stream)
            try await player.open()
            guard current?.id == play.id, self.view === view, !said else {
                player.close()
                return
            }
            self.index = index
            self.player = player
            view.attach(player)
            player.seek(to: play.start > 5 ? play.start : 0)
            player.play()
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
            guard current?.id == play.id, self.view === view else { return }
            // The connection or Google failed while the film was being read: said over the film's window.
            if stream.recentFailure != nil || stream.refusalNow() != nil || error is URLError || error is GoogleDrive.Failure {
                failed(why(error))
                return
            }
            giveToApple(play, at: play.start, "couldn’t open it", error)
        }
    }

    /// The app's own player can't open this film or can't go on with it: Apple's player has it for the next ten
    /// minutes (`gaveUp`), from [seconds] in, and says why if it can't play it either.
    private func giveToApple(_ play: PhonePlay, at seconds: Double, _ what: String, _ error: Error?) {
        Self.gaveUp[play.key] = Date()
        Self.gaveUpTimes[play.key, default: 0] += 1
        Diagnostics.shared.notePlayback("\(play.title): the app’s own player \(what) (\(PlayCrumb.trail(error))); Apple’s player has it for now")
        var on = play
        on.start = seconds.isFinite ? max(0, seconds) : play.start
        closeForAnother()
        MacPlayer.shared.present(on)
    }

    /// Closes the film showing here, without a word (another player, or another film, takes over).
    func closeForAnother() {
        // (An alert up over the film goes with its window.)
        if let w = window, let sheet = w.attachedSheet { w.endSheet(sheet) }
        window?.close()
    }

    // MARK: While it plays

    private func tick() {
        guard let player, let play = current, let view else { return }
        ticks += 1
        let state = player.state
        if state == .playing, !started {
            started = true
            Self.gaveUpTimes[play.key] = nil
        }
        stayAwake(state == .playing || state == .waiting)
        rest(state)
        if state != lastState {
            lastState = state
            nowPlaying()
        }
        if ticks % 10 == 0 {
            report()
            nowPlaying()
        }
        if state == .ended {
            // Played to its end: closed, where it got to kept (a film that got to its end is marked watched by that).
            window?.close()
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
                present(again)
                return
            }
        }
        if state == .failed, !said {
            let error = player.failure
            // The connection or Google: said. Anything else is this player's trouble with the film: opened again
            // here, or Apple's player has it.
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
        // seconds, or waiting half a minute with nothing owed to it by the stream.
        let time = player.time
        let idle = state == .waiting && stream?.owingNow() == false && stream?.recentFailure == nil
        if !said, !view.scrubbing, state == .playing || idle, abs(time - lastTime) < 0.05 {
            stoodStill += 1
        } else {
            stoodStill = 0
        }
        lastTime = time
        if stoodStill >= (state == .playing ? 10 : 30) {
            stoodStill = 0
            openAgainOrGive(play, player, state == .playing ? "stood still while playing" : "waited with nothing to wait for", nil)
            return
        }
    }

    /// The film can't go on here as it stands ([what]), and it isn't the connection: let go of and opened again here,
    /// from just before where it stopped. Once in five minutes for a film; a second time so soon, Apple's player has
    /// it.
    private func openAgainOrGive(_ play: PhonePlay, _ player: FilmPlayer, _ what: String, _ error: Error?) {
        let at = player.time
        guard Self.openedAgain[play.key].map({ Date().timeIntervalSince($0) > 300 }) ?? true else {
            giveToApple(play, at: at, "\(what) at \(PhonePlayback.clock(at))", error)
            return
        }
        Self.openedAgain[play.key] = Date()
        // Opened from the index kept on this Mac: read from Google again this time.
        if let index, index.file != nil, !index.fresh, case .drive(let id) = play.source { FilmIndex.forget(id) }
        let from = max(0, at - 3)
        Diagnostics.shared.notePlayback("\(play.title), the app’s own player: \(what) at \(PhonePlayback.clock(at)) (\(PlayCrumb.trail(error))); let go of and opened again from \(PhonePlayback.clock(from))")
        report()
        var again = play
        again.start = from
        present(again)
    }

    /// Another device had got to [seconds] in the film just started here (`PhonePlayback.catchUp`): moved there, if
    /// it's this film and still where it was started.
    func catchUp(_ play: PhonePlay, to seconds: Double) -> PhonePlayback.CaughtUp {
        guard current?.id == play.id else { return .no }
        // (Still being opened, or not playing yet: asked again in a moment.)
        guard let player, started else { return .opening }
        if let not = PhonePlayback.awayFromStart(play, now: player.time) { return not }
        player.seek(to: seconds)
        return .moved
    }

    /// Where it got to, once it has played (one that never started would only stamp its old place as the newest).
    private func report() {
        // (Nothing of a film check's film is kept.)
        guard started, !MacFilmCheck.on, let player, let play = current else { return }
        let pos = player.time, length = player.length
        guard pos > 0, !PhonePlayback.holdsPlace(play) else { return }
        // Only once it has moved from where it was started: opened and closed again, a film stamped the place this
        // device had for it (which another may have moved on from) as the family's newest.
        if !leftStart {
            guard abs(pos - play.start) >= 3 else { return }
            leftStart = true
        }
        DriveLibrary.shared.played(play.key, title: play.title, pos: pos * 1000, dur: length * 1000)
    }

    /// The display stays awake while the film plays.
    private func stayAwake(_ on: Bool) {
        if on, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Playing a film")
        } else if !on, let a = awake {
            ProcessInfo.processInfo.endActivity(a)
            awake = nil
        }
    }

    // MARK: Saying why not

    private func why(_ error: Error?) -> String {
        guard let play = current else { return PhonePlayback.tooSlow }
        return stream?.refusalNow() ?? PhonePlayback.failure(stream?.recentFailure ?? error, play)
    }

    private func failed(_ words: String) {
        guard let w = window, let play = current, !said else { return }
        said = true
        player?.pause()
        Diagnostics.shared.notePlayback("\(play.title), the app’s own player: couldn’t go on: \(words) [the player: \(PlayCrumb.trail(player?.failure)); the stream: \(PlayCrumb.trail(stream?.recentFailure))]")
        let alert = NSAlert()
        alert.messageText = "Can’t Play This Here"
        alert.informativeText = words
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: w) { _ in w.close() }
    }

    // MARK: The title bar and the controls

    /// The pointer moved over the film's window: its title bar and controls are back.
    private func pointerMoved() {
        pointerAt = Date()
        titleBar(shown: true)
        view?.showControls(true)
    }

    /// Each second: once the pointer has rested three seconds while the film plays, the title bar and the controls
    /// fade away and the film has the whole window. Not while the pointer rests on either, while the film is being
    /// moved along, or while a menu of the controls is open.
    private func rest(_ state: FilmPlayer.State) {
        guard let w = window, let view else { return }
        guard state == .playing else {
            // Stopped or waiting: the controls show, and stay.
            if state == .paused || state == .failed { view.showControls(true) }
            return
        }
        guard Date().timeIntervalSince(pointerAt) >= 3, !view.scrubbing, !view.menuOpen else { return }
        let at = w.mouseLocationOutsideOfEventStream
        let inside = at.x >= 0 && at.x <= w.frame.width && at.y >= 0 && at.y <= w.frame.height
        if inside, view.pointerOnControls(at) { return }
        view.showControls(false)
        if w.styleMask.contains(.fullScreen) { return }
        if inside, at.y >= w.contentLayoutRect.maxY { return }
        titleBar(shown: false)
    }

    /// Fades the title bar in or out: the window's three buttons and its title.
    private func titleBar(shown: Bool) {
        guard let w = window, let film = w.contentView, var bar = w.standardWindowButton(.closeButton)?.superview else { return }
        while let above = bar.superview, !film.isDescendant(of: above) { bar = above }
        guard (bar.alphaValue > 0.5) != shown else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            bar.animator().alphaValue = shown ? 1 : 0
        }
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        pointerMoved()
    }

    // MARK: The keyboard's media keys and Now Playing

    private func nowPlaying() {
        guard let player, let play = current else { return }
        let playing = player.state == .playing
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: play.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.time,
            MPMediaItemPropertyPlaybackDuration: player.length,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? (view?.speed ?? 1.0) : 0.0,
        ]
        MPNowPlayingInfoCenter.default().playbackState = playing || player.state == .waiting ? .playing : .paused
    }

    private func commandsOn() {
        commandsOff()
        let center = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ act: @escaping (FilmPlayer) -> Void) {
            command.isEnabled = true
            let target = command.addTarget { [weak self] _ in
                guard let player = self?.player else { return .commandFailed }
                act(player)
                return .success
            }
            commands.append((command, target))
        }
        on(center.playCommand) { $0.play() }
        on(center.pauseCommand) { $0.pause() }
        on(center.togglePlayPauseCommand) { player in
            if player.state == .paused || player.state == .ended { player.play() } else { player.pause() }
        }
    }

    private func commandsOff() {
        for c in commands { c.command.removeTarget(c.target) }
        commands = []
    }

    // MARK: Ending

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        report()
        if begun, let player, let play = current, let stream {
            let n = player.notes
            let waits = n.waits == 1 ? "1 stop to wait" : "\(n.waits) stops to wait"
            Diagnostics.shared.notePlayback("\(play.title) via the app’s own player on \(PhonePlayback.deviceName): \(waits) (\(String(format: "%.1f", n.waited)) s), asked Google for \(stream.askedNow())")
        }
        if !MacFilmCheck.on {
            // Queued, not waited for: the window froze as it closed while the whole library was written.
            DriveLibrary.shared.flush(wait: false)
            // Watch shows where it was left off at once.
            DriveLibrary.shared.playStopped()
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
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        stayAwake(false)
        view?.detach()
        player?.close()
        player = nil
        stream = nil
        index = nil
        current = nil
        view = nil
        begun = false
        // Its place is kept already: the name is free for the next film's window.
        _ = window?.setFrameAutosaveName("")
        window?.delegate = nil
        window = nil
    }

    // MARK: The film check

    /// The film check's line (`MacFilmCheck`): where the film is and how the player, its window and its stream stand.
    var checkLine: String? {
        guard let play = current else { return nil }
        guard let player else { return "the app’s own player: opening \(play.title)" }
        let n = player.notes
        return "the app’s own player at \(PhonePlayback.clock(player.time)) of \(PhonePlayback.clock(player.length)) (\(player.state)), "
            + "\(n.waits) stops to wait (\(String(format: "%.1f", n.waited)) s), decoders started afresh \(n.mended) times, "
            + "its sound’s clock found stopped \(n.clockStops) times; window: \(view?.checkLine ?? "none"); stream: \(stream?.askedNow() ?? "none")"
    }

    /// Something the film check does to the film, as someone watching would. False when no film is open here.
    func checkDo(_ what: String, _ value: Double?) -> Bool {
        guard current != nil else { return false }
        guard let player else { return true }
        switch what {
        case "seek": if let value { player.seek(to: value) }
        case "pause": player.pause()
        case "play": player.play()
        case "close": window?.close()
        default: view?.checkDo(what, value)
        }
        return true
    }

    /// The film's window, for a picture of it (`MacFilmCheck`).
    var checkWindow: NSWindow? { window }
}

/// The view the film's picture is drawn in: Apple's display layer for frames handed to it one at a time.
private final class MacPictureView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func makeBackingLayer() -> CALayer {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        return layer
    }

    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

/// What fills the app's own player's window on a Mac: the film's picture, its subtitles, and controls that come with
/// the pointer and go again by themselves: ten seconds back, Play or Pause, ten seconds on, a bar to move through the
/// film, and a menu for the speed, the sound tracks and the subtitles. Space plays and pauses, the arrows step ten
/// seconds, F is full screen (as is a double click).
final class MacFilmView: NSView {
    var onPointer: (() -> Void)?
    /// The bar is being dragged along the film; a menu of the controls is open.
    private(set) var scrubbing = false
    private(set) var menuOpen = false
    private(set) var speed = 1.0

    private var player: FilmPlayer?
    private let picture = MacPictureView(frame: .zero)
    private let spinner = NSProgressIndicator()
    private let wordsLabel = NSTextField(wrappingLabelWithString: "")
    private let bar = NSVisualEffectView()
    private let playButton = NSButton()
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let optionsButton = NSButton()
    private let slider = NSSlider()
    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let leftLabel = NSTextField(labelWithString: "")
    private var refresher: Timer?
    private var shownPlaying: Bool?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        picture.frame = bounds
        picture.autoresizingMask = [.width, .height]
        addSubview(picture)

        spinner.style = .spinning
        spinner.controlSize = .large
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)
        spinner.startAnimation(nil)

        wordsLabel.alignment = .center
        wordsLabel.textColor = .white
        wordsLabel.font = .systemFont(ofSize: 26, weight: .semibold)
        wordsLabel.maximumNumberOfLines = 4
        wordsLabel.isSelectable = false
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.9)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        wordsLabel.shadow = shadow
        wordsLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(wordsLabel)

        bar.material = .hudWindow
        bar.blendingMode = .withinWindow
        bar.state = .active
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 14
        bar.layer?.masksToBounds = true
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)

        func button(_ b: NSButton, _ symbol: String, _ name: String, _ size: CGFloat, _ action: Selector) {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .semibold))
            b.imagePosition = .imageOnly
            b.isBordered = false
            b.contentTintColor = .white
            b.target = self
            b.action = action
            b.toolTip = name
            b.setAccessibilityLabel(name)
            b.refusesFirstResponder = true
        }
        button(backButton, "gobackward.10", "Back 10 Seconds", 17, #selector(back))
        button(playButton, "pause.fill", "Pause", 22, #selector(playPause))
        button(forwardButton, "goforward.10", "Forward 10 Seconds", 17, #selector(forward))
        button(optionsButton, "ellipsis.circle", "Speed, Audio and Subtitles", 17, #selector(options))

        for label in [elapsedLabel, leftLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            label.textColor = .white
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        slider.minValue = 0
        slider.maxValue = 1
        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(scrubbed)
        slider.refusesFirstResponder = true
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [backButton, playButton, forwardButton, elapsedLabel, slider, leftLabel, optionsButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(row)

        let wide = bar.widthAnchor.constraint(equalToConstant: 760)
        wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.centerXAnchor.constraint(equalTo: centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            bar.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 18),
            wide,
            bar.heightAnchor.constraint(equalToConstant: 46),
            row.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),
            row.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            wordsLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            wordsLabel.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -14),
            wordsLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 40),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    // MARK: The film

    /// The film's picture goes to this view, and its state and subtitles are followed.
    func attach(_ player: FilmPlayer) {
        self.player = player
        player.show(on: picture.display.sampleBufferRenderer)
        player.onChange = { [weak self] in self?.refresh() }
        player.onWords = { [weak self] line in self?.wordsLabel.stringValue = line ?? "" }
        refresher?.invalidate()
        refresher = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    /// The film is over for this view.
    func detach() {
        refresher?.invalidate()
        refresher = nil
        player?.onChange = nil
        player?.onWords = nil
        player = nil
    }

    private func refresh() {
        guard let player else { return }
        let state = player.state
        if state == .waiting || state == .idle { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        let playing = state == .playing || state == .waiting
        if shownPlaying != playing {
            shownPlaying = playing
            let name = playing ? "Pause" : "Play"
            playButton.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: name)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
            playButton.toolTip = name
            playButton.setAccessibilityLabel(name)
        }
        let length = player.length
        guard !scrubbing else { return }
        let time = min(player.time, length > 0 ? length : player.time)
        slider.maxValue = max(length, 1)
        slider.doubleValue = time
        labels(time, length)
    }

    private func labels(_ time: Double, _ length: Double) {
        elapsedLabel.stringValue = Self.clock(time)
        leftLabel.stringValue = length > 0 ? "-" + Self.clock(max(0, length - time)) : ""
    }

    /// "1:02:03" or "2:03".
    private static func clock(_ seconds: Double) -> String {
        let s = seconds.isFinite ? max(0, Int(seconds)) : 0
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: The controls

    func showControls(_ on: Bool) {
        guard (bar.alphaValue > 0.5) != on else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            bar.animator().alphaValue = on ? 1 : 0
        }
    }

    /// Whether the pointer, at [point] in the window, is on the controls.
    func pointerOnControls(_ point: NSPoint) -> Bool {
        bar.alphaValue > 0.5 && bar.frame.insetBy(dx: -8, dy: -8).contains(convert(point, from: nil))
    }

    @objc private func playPause() {
        guard let player else { return }
        if player.state == .paused || player.state == .ended { player.play() } else { player.pause() }
        onPointer?()
    }

    @objc private func back() { step(-10) }
    @objc private func forward() { step(10) }

    private func step(_ seconds: Double) {
        guard let player else { return }
        let length = player.length
        let to = max(0, player.time + seconds)
        player.seek(to: length > 0 ? min(to, max(0, length - 1)) : to)
        onPointer?()
    }

    /// The bar dragged: the times follow it, and the film goes there when it's let go.
    @objc private func scrubbed() {
        guard let player else { return }
        // Being dragged only while the mouse is down on it. Anything else that moves the bar (a scroll over it,
        // VoiceOver) is a move made and done: taken for a drag, it left the bar "being dragged" for good, and the
        // times stopped following the film.
        let type = NSApp.currentEvent?.type
        scrubbing = type == .leftMouseDown || type == .leftMouseDragged
        let length = player.length
        // (Not into the film's last seconds: let go at the end of the bar, the film ended at once, closed, and was
        // marked watched with its place gone.)
        let to = length > 20 ? min(slider.doubleValue, length - 10) : slider.doubleValue
        labels(to, length)
        if !scrubbing { player.seek(to: to) }
        onPointer?()
    }

    /// A track's language in words ("English"), or [other] when the file doesn't say.
    private static func language(_ code: String?, else other: String) -> String {
        guard let code, !code.isEmpty, code != "und" else { return other }
        return Locale.current.localizedString(forIdentifier: code) ?? code
    }

    /// The speed, the sound tracks and the subtitles to choose from.
    private func optionsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func header(_ title: String) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(NSMenuItem.sectionHeader(title: title))
        }
        func item(_ title: String, on: Bool, _ pick: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(picked(_:)), keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            item.representedObject = Pick(pick)
            menu.addItem(item)
        }
        header("Speed")
        for times in [0.5, 0.75, 1, 1.25, 1.5, 2] {
            item(times == 1 ? "Normal" : String(format: "%g×", times), on: times == speed) { [weak self] in
                self?.speed = times
                self?.player?.speed(times)
            }
        }
        guard let player else { return menu }
        let film = player.film
        let sounds = film.sounds.filter { $0.playable }
        if sounds.count > 1 {
            header("Audio")
            for (i, s) in sounds.enumerated() {
                item(Self.language(s.language, else: "Track \(i + 1)") + " · \(s.channels) channels", on: s.id == film.sound) { [weak self] in
                    self?.player?.choose(sound: s.id)
                }
            }
        }
        if !film.words.isEmpty {
            header("Subtitles")
            item("Off", on: film.showing == nil) { [weak self] in
                self?.player?.choose(words: nil)
                self?.wordsLabel.stringValue = ""
            }
            for (i, w) in film.words.enumerated() {
                item(Self.language(w.language, else: "Track \(i + 1)"), on: w.id == film.showing) { [weak self] in
                    self?.player?.choose(words: w.id)
                }
            }
        }
        return menu
    }

    /// What a menu item does when it's picked.
    private final class Pick: NSObject {
        let act: () -> Void
        init(_ act: @escaping () -> Void) { self.act = act }
    }

    @objc private func picked(_ item: NSMenuItem) {
        (item.representedObject as? Pick)?.act()
    }

    @objc private func options() {
        menuOpen = true
        optionsMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: optionsButton.bounds.height + 6), in: optionsButton)
        menuOpen = false
        onPointer?()
    }

    // MARK: The pointer and the keyboard

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways], owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { onPointer?() }

    override func mouseDown(with event: NSEvent) {
        onPointer?()
        if event.clickCount == 2 { window?.toggleFullScreen(nil) }
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        guard plain else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 49: playPause()                         // Space
        case 123: step(-10)                          // Left
        case 124: step(10)                           // Right
        case 3: window?.toggleFullScreen(nil)        // F
        case 53:                                     // Esc: out of full screen
            if window?.styleMask.contains(.fullScreen) == true { window?.toggleFullScreen(nil) } else { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }

    // MARK: The film check

    /// The film check's line: how the window stands.
    var checkLine: String {
        var bits = [bar.alphaValue > 0.5 ? "controls showing" : "controls hidden"]
        bits.append(shownPlaying == true ? "its button says Pause" : "its button says Play")
        bits.append("the bar at \(Self.clock(slider.doubleValue)) of \(Self.clock(slider.maxValue))")
        bits.append("\(elapsedLabel.stringValue) / \(leftLabel.stringValue)")
        if speed != 1 { bits.append(String(format: "%g× speed", speed)) }
        if !wordsLabel.stringValue.isEmpty { bits.append("subtitles on screen") }
        if window?.styleMask.contains(.fullScreen) == true { bits.append("full screen") }
        return bits.joined(separator: ", ")
    }

    /// Something the film check does to the window, as someone at the Mac would.
    func checkDo(_ what: String, _ value: Double?) {
        switch what {
        case "controls": onPointer?()
        case "speed":
            if let value {
                speed = value
                player?.speed(value)
            }
        case "back": back()
        case "forward": forward()
        case "playpause": playPause()
        case "space":
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window?.windowNumber ?? 0,
                                            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) {
                keyDown(with: event)
            }
        case "words":
            if let first = player?.film.words.first { player?.choose(words: value == 0 ? nil : first.id) }
        case "menu":
            // The menu as it would open, in words (opening it would wait for someone to close it).
            let titles = optionsMenu().items.map { $0.isSeparatorItem ? "—" : ($0.state == .on ? "✓ " : "") + $0.title }
            MacFilmCheck.say("CHECK   the menu: " + titles.joined(separator: " | "))
        default: break
        }
    }
}
