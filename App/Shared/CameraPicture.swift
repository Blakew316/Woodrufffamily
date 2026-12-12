#if os(iOS)
import UIKit
import AVFoundation
import CoreMedia
import CoreVideo
import WebRTC

/// iPhone and iPad: a camera's picture from Google's stream, put on screen by the app itself.
///
/// The library's own view for the iPhone (`RTCMTLVideoView`) draws a frame only when its time stamp differs from the
/// last one it drew, starting from 0, and the library stamps every frame of a low-delay stream (one whose sender asks
/// for no play-out delay, as a camera does) with 0: such a stream's frames all came, the camera said "Live", and the
/// view stayed black. The Mac's view has no such check, so the same stream played there.
///
/// Here every frame that comes is shown, whatever its stamp: handed to the system's video layer as the decoder made
/// it. If that layer can't show them (it says so, or has nothing to show after two seconds on screen), they're drawn
/// as pictures instead, the way the cameras' stills are made, about fifteen a second. What was put on screen is
/// counted (`report`), so "Live" is said for a picture that is there, and the iPhone's own lines in the Macs' log say
/// how it was drawn.
final class CameraPicture: UIView, RTCVideoRenderer {
    /// The picture's size when it changes, on the main thread.
    var onSize: ((CGSize) -> Void)?
    /// The camera check only: drawn as pictures from the start.
    var picturesOnly = false

    private let video: AVSampleBufferDisplayLayer = {
        let l = AVSampleBufferDisplayLayer()
        l.videoGravity = .resizeAspectFill
        l.backgroundColor = UIColor.black.cgColor
        l.actions = CameraPicture.still
        return l
    }()
    /// The picture drawn as pictures (over the video layer, hidden until that's how it's drawn).
    private let pictures: CALayer = {
        let l = CALayer()
        l.contentsGravity = .resizeAspectFill
        l.masksToBounds = true
        l.isHidden = true
        l.backgroundColor = UIColor.black.cgColor
        l.actions = CameraPicture.still
        return l
    }()
    /// Nothing fades or slides: one frame simply replaces the last.
    private static let still: [String: CAAction] = ["contents": NSNull(), "hidden": NSNull(), "bounds": NSNull(),
                                                    "position": NSNull(), "frame": NSNull(), "transform": NSNull()]

    /// What the stream's thread and the main thread share.
    private let lock = NSLock()
    private var newest: RTCVideoFrame?
    private var waiting = false
    private var came = 0
    private var shown = 0
    private var shownAsPictures = 0
    private var shownAt = Date.distantPast
    private var firstStamp: Int64?
    private var stampsDiffer = false
    private var trouble: String?
    private var asPictures = false
    private var converting = false

    // The main thread's own.
    private var format: CMVideoFormatDescription?
    private var rotation = RTCVideoRotation._0
    private var failures = 0
    /// Since when frames have gone to the video layer while it's in a window (it has two seconds to show one).
    private var layerSince: Date?
    private var lastPictureAt = Date.distantPast
    /// How many times the video layer has given up on this view.
    private var gaveUp = 0

    /// Pictures are made here, one view's at a time.
    private static let making = DispatchQueue(label: "com.woodruff.family.camera-picture", qos: .userInitiated)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        layer.addSublayer(video)
        layer.addSublayer(pictures)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        place()
    }

    /// Both layers fill the view, turned as the frames say they're to be shown.
    private func place() {
        let b = bounds
        let turned = rotation == ._90 || rotation == ._270
        let size = turned ? CGSize(width: b.height, height: b.width) : b.size
        let angle: CGFloat
        switch rotation {
        case ._90: angle = .pi / 2
        case ._180: angle = .pi
        case ._270: angle = -.pi / 2
        default: angle = 0
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in [video, pictures] as [CALayer] {
            l.setAffineTransform(.identity)
            l.bounds = CGRect(origin: .zero, size: size)
            l.position = CGPoint(x: b.midX, y: b.midY)
            l.setAffineTransform(CGAffineTransform(rotationAngle: angle))
        }
        CATransaction.commit()
    }

    // MARK: What was drawn

    /// When a frame was last put on screen (long ago, before any of this connection's).
    var lastShownAt: Date { lock.lock(); defer { lock.unlock() }; return shownAt }

    struct Report {
        /// Frames the stream gave, and frames put on screen.
        var came = 0, shown = 0
        /// How many of those on screen were drawn as pictures (the rest went to the video layer).
        var pictures = 0
        /// The frames' time stamps: nil before any; false when every one was the same (the first's is `firstStamp`).
        var stampsDiffer: Bool?
        var firstStamp: Int64 = 0
        /// Why the video layer couldn't, when it couldn't.
        var trouble: String?

        /// For the iPhone's lines in the Macs' log.
        var words: String {
            var s = "drawn \(shown) of \(came) frames "
            if pictures == 0 { s += "by the video layer" }
            else if pictures == shown { s += "as pictures" }
            else { s += "(\(pictures) as pictures, the rest by the video layer)" }
            if let d = stampsDiffer { s += d ? ", time stamps differ" : ", every time stamp \(firstStamp)" }
            if let t = trouble { s += " (\(t))" }
            return s
        }
    }

    var report: Report {
        lock.lock(); defer { lock.unlock() }
        return Report(came: came, shown: shown, pictures: shownAsPictures, stampsDiffer: came == 0 ? nil : stampsDiffer,
                      firstStamp: firstStamp ?? 0, trouble: trouble)
    }

    /// A connection ended (or a new one is starting): the counts start again, and the next one's frames go to the
    /// video layer first again. The picture stays where it is. On the main thread.
    func connectionEnded() {
        lock.lock()
        newest = nil
        came = 0; shown = 0; shownAsPictures = 0
        shownAt = .distantPast
        firstStamp = nil; stampsDiffer = false
        // (A video layer that has given up twice isn't tried a third time: each try is two seconds without a picture.)
        if gaveUp < 2 {
            asPictures = false
            trouble = nil
        }
        lock.unlock()
        failures = 0
        layerSince = nil
    }

    // MARK: RTCVideoRenderer (called on the stream's own thread)

    func setSize(_ size: CGSize) {
        DispatchQueue.main.async { [weak self] in self?.onSize?(size) }
    }

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        lock.lock()
        came += 1
        if let first = firstStamp { if frame.timeStampNs != first { stampsDiffer = true } } else { firstStamp = frame.timeStampNs }
        newest = frame
        // One turn of the main thread at a time: a busy one shows the newest frame when it gets there, not each in turn.
        let ask = !waiting
        waiting = true
        lock.unlock()
        if ask { DispatchQueue.main.async { [weak self] in self?.draw() } }
    }

    // MARK: Drawing (main thread)

    private func draw() {
        lock.lock()
        let frame = newest
        newest = nil
        waiting = false
        let byPictures = asPictures || picturesOnly
        lock.unlock()
        guard let frame else { return }
        if frame.rotation != rotation {
            rotation = frame.rotation
            place()
        }
        if !byPictures, toLayer(frame) { return }
        asPicture(frame)
    }

    /// The frame handed to the video layer as the decoder made it. False when it can't go there (not the decoder's own
    /// buffer, or the layer has given up): drawn as a picture then.
    private func toLayer(_ frame: RTCVideoFrame) -> Bool {
        guard let pixels = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer, CVPixelBufferGetIOSurface(pixels) != nil else {
            return false
        }
        let renderer = video.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            failures += 1
            let why = renderer.error.map { ($0 as NSError).domain + " \(($0 as NSError).code)" } ?? "it needed starting again"
            if failures >= 3 { return giveUpOnLayer("the video layer failed: \(why)") }
            renderer.flush()
        }
        guard let sample = sample(pixels) else {
            failures += 1
            if failures >= 3 { return giveUpOnLayer("no sample could be made of a frame") }
            return true
        }
        renderer.enqueue(sample)
        if renderer.status == .failed { return true }   // looked at again with the next frame
        let now = Date()
        // On screen, in the app in front, with frames for two seconds and nothing of them to show: pictures from
        // here. (Only there: a layer nobody can see needn't have anything ready, and that's no fault of its.)
        if window != nil, UIApplication.shared.applicationState == .active {
            if video.isReadyForDisplay {
                failures = 0
                layerSince = nil
            } else if let since = layerSince {
                if now.timeIntervalSince(since) > 2 { return giveUpOnLayer("the video layer showed nothing in 2 s") }
                return true
            } else {
                layerSince = now
                return true
            }
        } else {
            layerSince = nil
        }
        // (Back on the video layer after a connection drawn as pictures: its last picture goes.)
        if !pictures.isHidden {
            pictures.isHidden = true
            pictures.contents = nil
        }
        lock.lock(); shown += 1; shownAt = now; lock.unlock()
        return true
    }

    private func giveUpOnLayer(_ why: String) -> Bool {
        gaveUp += 1
        lock.lock(); asPictures = true; trouble = why; lock.unlock()
        return false
    }

    private func sample(_ pixels: CVPixelBuffer) -> CMSampleBuffer? {
        if format.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: pixels) }) ?? true {
            var made: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescriptionOut: &made)
            format = made
        }
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                              formatDescription: format, sampleTiming: &timing, sampleBufferOut: &out)
        guard status == noErr, let sample = out else { return nil }
        // Shown as it comes: these frames have no clock to wait for.
        if let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(all) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    /// The frame as a picture (made off the main thread, one at a time, about fifteen a second at most).
    private func asPicture(_ frame: RTCVideoFrame) {
        let now = Date()
        lock.lock()
        let busy = converting
        if !busy, now.timeIntervalSince(lastPictureAt) >= 1.0 / 16 { converting = true } else { lock.unlock(); return }
        lock.unlock()
        lastPictureAt = now
        Self.making.async { [weak self] in
            let image = FrameGrabber.picture(frame, maxSide: 1280)
            DispatchQueue.main.async {
                guard let self else { return }
                self.lock.lock(); self.converting = false; self.lock.unlock()
                guard let image else { return }
                self.pictures.contents = image
                if self.pictures.isHidden { self.pictures.isHidden = false }
                self.lock.lock(); self.shown += 1; self.shownAsPictures += 1; self.shownAt = Date(); self.lock.unlock()
            }
        }
    }
}
#endif
