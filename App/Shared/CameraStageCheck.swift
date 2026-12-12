#if os(iOS)
import SwiftUI
import UIKit

/// A camera's big view opened from its tile, without a camera, to see where the camera's one picture view ends up: run
/// in a simulator, as `CameraPictureCheck` is. GitHub's machines run it for every push (`camera-view.yml`); it isn't
/// run on one of the family's Macs (a simulator there plays through the Mac's speakers).
///
///     xcrun simctl launch --console <device> com.blakew316.woodruff -demo YES -cameraStageCheck YES
///
/// A page over the app holds one camera tile, of a camera that doesn't exist (nothing is asked of Google, and no
/// picture comes). It's opened the way a tap opens it, with the tile, the presenter and the big view the app itself
/// uses; closed; opened again; and opened a third time with its status changing as it opens, as a real camera's does
/// (every tile is drawn again for each change). Twenty times a second it looks where the picture's view is, and
/// prints each change ("CHECK stage …": in the tile's frame, in the big view's, or in none, and where on screen). It
/// ends with "CHECK stage result: ok" or "CHECK stage result: WRONG" and what each step found.
///
/// Only this launch's own arguments are read, never a saved setting: nothing on one of the family's devices turns it on.
@MainActor
enum CameraStageCheck {
    private static var started = false
    private static var window: UIWindow?
    private static let camera = NestCameras.Camera(id: "enterprises/stage-check/devices/stage-check", name: "Stage check",
                                                   room: nil, doorbell: false, webRTC: true)
    fileprivate static let opens = Notification.Name("CameraStageCheck.opens")
    fileprivate static let closes = Notification.Name("CameraStageCheck.closes")

    static func startIfAsked() {
        let given = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        func text(_ key: String) -> String? { (given[key] as? String) ?? (given[key] as? NSNumber)?.stringValue }
        guard !started, let on = text("cameraStageCheck"), ["yes", "true", "1"].contains(on.lowercased()) else { return }
        started = true
        Task { @MainActor in
            // The app's own start comes first.
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await run()
        }
    }

    private static func say(_ words: String) { CameraPictureCheck.say("CHECK stage " + words) }

    /// Where the picture's view was found.
    private struct Place {
        /// In the big view's frame, on screen and not hidden.
        var big = false
        /// In the tile's frame, on screen and not hidden.
        var tile = false
        var words = ""
    }

    private static func look(_ p: LivePlayer) -> Place {
        let s = p.surface
        let marked = CameraStreams.shared.expanded == camera.id ? " (the camera is marked open)" : ""
        guard s.superview != nil else { return Place(words: "the picture’s view is in no frame" + marked) }
        guard s.window != nil else { return Place(words: "the picture’s view is in a frame that is in no window" + marked) }
        let r = s.convert(s.bounds, to: nil)
        var hidden = false
        var v: UIView? = s
        while let x = v {
            if x.isHidden || x.alpha < 0.01 { hidden = true }
            v = x.superview
        }
        // (The tile is 220 points wide; the big view's card is the screen's width less its margins.)
        let big = r.width > 260
        let seen = !hidden && r.width > 50 && r.height > 50
        let size = "\(Int(r.width.rounded()))×\(Int(r.height.rounded())) at \(Int(r.minX.rounded())),\(Int(r.minY.rounded()))"
        return Place(big: big && seen, tile: !big && seen,
                     words: "the picture’s view is in " + (big ? "the big view" : "the tile") + ", " + size + (hidden ? ", hidden" : "") + marked)
    }

    /// Looks where the picture's view is, twenty times a second for [seconds]: each change is printed, and how it
    /// stood at the end comes back. [each] runs before every look (the third opening's status changes).
    private static func watch(_ p: LivePlayer, for seconds: Double, as step: String, each: ((Double) -> Void)? = nil) async -> Place {
        let began = Date()
        var last = ""
        var place = look(p)
        while true {
            let t = Date().timeIntervalSince(began)
            each?(t)
            place = look(p)
            if place.words != last {
                last = place.words
                say(step + String(format: ", %.2f s: ", t) + place.words)
            }
            if t >= seconds { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return place
    }

    private static func run() async {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            say("result: WRONG (no window to show the page in)")
            return
        }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.rootViewController = UIHostingController(rootView: Page(camera: camera))
        w.isHidden = false
        window = w
        let player = CameraStreams.shared.player(camera)
        func yes(_ b: Bool) -> String { b ? "yes" : "NO" }

        // The tile makes its picture's frame once it has been drawn.
        let start = await watch(player, for: 3, as: "tile")
        NotificationCenter.default.post(name: opens, object: nil)
        let first = await watch(player, for: 5, as: "opened")
        NotificationCenter.default.post(name: closes, object: nil)
        let back = await watch(player, for: 3, as: "closed")
        NotificationCenter.default.post(name: opens, object: nil)
        let second = await watch(player, for: 5, as: "opened again")
        NotificationCenter.default.post(name: closes, object: nil)
        let backAgain = await watch(player, for: 3, as: "closed again")
        // A real camera's status changes as it opens (its stream starts over for the big view), and every tile is
        // drawn again for each change: said here the way a player says it, for the first second and a half.
        NotificationCenter.default.post(name: opens, object: nil)
        var said = 0
        let third = await watch(player, for: 5, as: "opened, status changing") { t in
            guard t < 1.5 else { return }
            said += 1
            player.onStatus?(said % 2 == 0 ? "Starting…" : "Live")
        }
        let good = start.tile && first.big && back.tile && second.big && backAgain.tile && third.big
        say("result: " + (good ? "ok" : "WRONG") + " (in the tile at first: \(yes(start.tile)); in the big view when opened: \(yes(first.big)); "
            + "back in the tile when closed: \(yes(back.tile)); in the big view when opened again: \(yes(second.big)); "
            + "back in the tile: \(yes(backAgain.tile)); in the big view when opened with its status changing: \(yes(third.big)))")
    }

    /// One tile on a plain page, with the presenter Home's pages open a camera through.
    private struct Page: View {
        let camera: NestCameras.Camera
        @State private var open: NestCameras.Camera?

        var body: some View {
            VStack(spacing: 0) {
                LiveCameraTile(camera: camera, compact: true, fill: true) { open = camera }
                    .frame(width: 220, height: 124)
                    .padding(.top, 70)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: 0.2).ignoresSafeArea())
            .cameraPresenter($open)
            .onReceive(NotificationCenter.default.publisher(for: CameraStageCheck.opens)) { _ in open = camera }
            .onReceive(NotificationCenter.default.publisher(for: CameraStageCheck.closes)) { _ in open = nil }
        }
    }
}
#endif
