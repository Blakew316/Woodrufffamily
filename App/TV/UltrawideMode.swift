import SwiftUI
import UIKit
import AVFoundation

/// Ultrawide mode (Settings → Watch → This Apple TV's Screen → LG UltraGear Monitor), for this Apple TV plugged into
/// a 21:9 screen set to stretch
/// the Apple TV's 16:9 picture sideways to fill it (the LG UltraGear's Full Wide). The Apple TV only ever sends 16:9 and
/// can't tell what it's plugged into, so it's switched on here by hand. While it's on, a film's screen is laid out at
/// the wide screen's shape and squeezed sideways by as much as the screen stretches it (`UltrawideStage`): the film
/// fills the screen, and the picture, the bar, the title and the subtitles keep their shape. Off (as it starts), the
/// film's screen is put up exactly as always. Each Apple TV keeps its own: none of these is one of the synced settings.
enum UltrawideMode {
    static let onKey = "watch.ultrawide"
    /// Fill (the default): the film covers the wide screen, a 16:9 one losing some of its top and bottom (a 2.39:1 film
    /// fills it almost exactly). Fit: the whole picture, with bars where it doesn't reach.
    static let fillKey = "watch.ultrawide.fill"
    /// How far it's squeezed: 16:9 over the screen's own shape.
    static let squeezeKey = "watch.ultrawide.squeeze"
    static let standardSqueeze = 0.744

    struct Screen: Hashable {
        let name: String
        let squeeze: Double
    }

    /// The wide screens it's made for, by their size: 1.778 / 2.389 for 3440 × 1440, 1.778 / 2.370 for 5120 × 2160.
    static let screens = [Screen(name: "3440 × 1440", squeeze: 0.744), Screen(name: "5120 × 2160", squeeze: 0.75)]

    static var isOn: Bool { UserDefaults.standard.bool(forKey: onKey) }
    static var fills: Bool { UserDefaults.standard.object(forKey: fillKey) as? Bool ?? true }
    static var squeeze: CGFloat {
        let s = UserDefaults.standard.object(forKey: squeezeKey) as? Double ?? standardSqueeze
        return CGFloat(min(1, max(0.5, s)))
    }

    /// Kept with each film's screen it puts up: UIKit holds a screen's transitioning delegate only weakly.
    nonisolated(unsafe) private static var stageKey: UInt8 = 0

    /// The film's screen, ready to be put up full screen: as it is, or (Ultrawide mode on) to be put up and taken down
    /// through an `UltrawideStage`, with its picture filling the wide screen or fitting in it.
    @MainActor
    static func prepare(_ screen: FilmScreen) -> FilmScreen {
        guard isOn else { return screen }
        let stage = UltrawideStage(squeeze: squeeze)
        objc_setAssociatedObject(screen, &stageKey, stage, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        screen.transitioningDelegate = stage
        // After the screen's own setup (which fits the picture): a new display layer for the picture takes its fit
        // from the one before.
        screen.loadViewIfNeeded()
        screen.picture.display.videoGravity = fills ? .resizeAspectFill : .resizeAspect
        return screen
    }
}

/// Puts a film's screen up laid out at the wide screen's shape, squeezed sideways into the Apple TV's 16:9 picture
/// (the screen stretches it back out), and takes it down again, fading. The film's screen is presented and dismissed
/// full screen as always: only where it sits, and how it comes and goes, are this.
final class UltrawideStage: NSObject, UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
    let squeeze: CGFloat

    init(squeeze: CGFloat) {
        self.squeeze = squeeze
    }

    /// [film] laid out wider than [area] by the screen's stretch (1920 points become 2581 at 0.744), then squeezed by
    /// [squeeze] so it covers [area] exactly. (A frame UIKit sets on it later keeps this: with the squeeze in place, a
    /// frame the size of the screen is the same wide layout.)
    static func place(_ film: UIView, in area: CGRect, squeeze: CGFloat) {
        film.transform = .identity
        film.bounds = CGRect(x: 0, y: 0, width: (area.width / squeeze).rounded(), height: area.height)
        film.center = CGPoint(x: area.midX, y: area.midY)
        film.transform = CGAffineTransform(scaleX: squeeze, y: 1)
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        self
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        self
    }

    func transitionDuration(using context: UIViewControllerContextTransitioning?) -> TimeInterval {
        context?.isAnimated == false ? 0 : 0.3
    }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        let box = context.containerView
        let time = transitionDuration(using: context)
        if context.viewController(forKey: .to)?.isBeingPresented == true {
            // Coming up: the film's screen, at the wide shape, fades in over what was there.
            guard let film = context.view(forKey: .to) else {
                context.completeTransition(!context.transitionWasCancelled)
                return
            }
            box.addSubview(film)
            Self.place(film, in: box.bounds, squeeze: squeeze)
            film.alpha = 0
            UIView.animate(withDuration: time, animations: { film.alpha = 1 }, completion: { _ in
                context.completeTransition(!context.transitionWasCancelled)
            })
        } else {
            // Going: what it covered back under it (taken away while the film was up, as under any full-screen
            // screen), and the film's screen fades out.
            let film = context.view(forKey: .from)
            if let under = context.view(forKey: .to), let page = context.viewController(forKey: .to) {
                let frame = context.finalFrame(for: page)
                under.frame = frame.isEmpty ? box.bounds : frame
                if let film, film.superview === box {
                    box.insertSubview(under, belowSubview: film)
                } else {
                    box.addSubview(under)
                }
            }
            UIView.animate(withDuration: time, animations: { film?.alpha = 0 }, completion: { _ in
                let done = !context.transitionWasCancelled
                if done { film?.removeFromSuperview() } else { film?.alpha = 1 }
                context.completeTransition(done)
            })
        }
    }
}

/// Settings → Watch on Apple TV, while the LG UltraGear is this Apple TV's screen (chosen under This Apple TV's
/// Screen, which switches Ultrawide mode on and off): how its films fill it.
struct UltrawideSection: View {
    @AppStorage(UltrawideMode.onKey) private var on = false
    @AppStorage(UltrawideMode.fillKey) private var fill = true
    @AppStorage(UltrawideMode.squeezeKey) private var squeeze = UltrawideMode.standardSqueeze

    var body: some View {
        if on {
            Section {
                Picker("Picture", selection: $fill) {
                    Text("Fill").tag(true)
                    Text("Fit").tag(false)
                }
                Picker("Monitor", selection: $squeeze) {
                    ForEach(UltrawideMode.screens, id: \.self) { s in
                        Text(s.name).tag(s.squeeze)
                    }
                }
            } header: {
                Text("LG UltraGear Monitor")
            } footer: {
                Text("Fill covers the whole monitor. Fit shows the whole picture.")
            }
        }
    }
}
