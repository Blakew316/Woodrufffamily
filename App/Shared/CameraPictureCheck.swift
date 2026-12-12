#if os(iOS)
import UIKit
import CoreVideo
import WebRTC

/// A camera's picture drawn without a camera, to see what the iPhone puts on screen of a stream like a camera's: run
/// in the simulator, on a Mac, as `PhoneFilmCheck` is.
///
///     xcrun simctl launch --console <device> com.blakew316.woodruff -demo YES -cameraPictureCheck YES
///
/// The app sends itself a moving picture over a connection of the same library the cameras play through (nothing
/// leaves the device, and no camera or sign-in is used), and shows what arrives three ways, one under the other:
/// the library's own iPhone view (`RTCMTLVideoView`, which the cameras' player used), the app's view
/// (`CameraPicture`), and the app's view drawing it as pictures. Once a second it prints how many frames came, their
/// time stamps, and what the app's views put on screen ("CHECK …"); a picture of the simulator's screen
/// (`xcrun simctl io <device> screenshot`) shows which of the three have the picture (the "CHECK views" line says
/// where each is, in the screenshot's pixels).
///
/// - `-cameraPictureCheckDelay normal`: the sender doesn't ask for no play-out delay. As it is (asking for none, as a
///   camera's stream does), every frame arrives stamped 0.
/// - `-cameraPictureCheckCodec vp8`: VP8 in place of H.264 (frames then come from the library's own decoder, not the
///   system's).
/// - `-cameraPictureCheckSeconds 12`: how long it runs.
///
/// Only this launch's own arguments are read, never a saved setting: nothing on one of the family's devices turns it on.
@MainActor
enum CameraPictureCheck {
    private static var run: Run?

    nonisolated static func say(_ words: String) {
        print(words)
        fflush(stdout)
    }

    static func startIfAsked() {
        let given = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        func text(_ key: String) -> String? { (given[key] as? String) ?? (given[key] as? NSNumber)?.stringValue }
        guard run == nil, let on = text("cameraPictureCheck"), ["yes", "true", "1"].contains(on.lowercased()) else { return }
        let lowDelay = text("cameraPictureCheckDelay") != "normal"
        let vp8 = text("cameraPictureCheckCodec") == "vp8"
        let seconds = max(5, text("cameraPictureCheckSeconds").flatMap { Double($0) } ?? 12)
        // Before the check's connections are made: the sender asks for no play-out delay, as a camera's stream does.
        if lowDelay { RTCInitFieldTrialDictionary(["WebRTC-ForceSendPlayoutDelay": "min_ms:0,max_ms:0"]) }
        let r = Run(lowDelay: lowDelay, vp8: vp8, seconds: seconds)
        run = r
        Task { @MainActor in
            // The app's own start comes first.
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            r.start()
        }
    }

    /// One side of the connection: what it finds out goes to the run, on the main thread.
    private final class Side: NSObject, RTCPeerConnectionDelegate {
        var onCandidate: ((RTCIceCandidate) -> Void)?
        var onTrack: ((RTCVideoTrack) -> Void)?
        var onState: ((RTCPeerConnectionState) -> Void)?

        func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
        func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
            DispatchQueue.main.async { [weak self] in self?.onCandidate?(candidate) }
        }
        func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
            DispatchQueue.main.async { [weak self] in self?.onState?(newState) }
        }
        func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
            guard let v = rtpReceiver.track as? RTCVideoTrack else { return }
            DispatchQueue.main.async { [weak self] in self?.onTrack?(v) }
        }
    }

    /// Counts the frames that arrive, as they are before anything draws them.
    private final class Counter: NSObject, RTCVideoRenderer {
        private let lock = NSLock()
        private var came = 0, first: Int64?, differ = false, own = 0

        func setSize(_ size: CGSize) {}
        func renderFrame(_ frame: RTCVideoFrame?) {
            guard let frame else { return }
            lock.lock()
            came += 1
            if let f = first { if frame.timeStampNs != f { differ = true } } else { first = frame.timeStampNs }
            if frame.buffer is RTCCVPixelBuffer { own += 1 }
            lock.unlock()
        }

        var words: String {
            lock.lock(); defer { lock.unlock() }
            guard came > 0 else { return "no frame has come" }
            let stamps = differ ? "time stamps differ" : "every time stamp \(first ?? 0)"
            return "\(came) frames came (\(own) from the system's decoder), \(stamps)"
        }
    }

    private final class Run {
        let lowDelay: Bool, vp8: Bool, seconds: Double
        private var factory: RTCPeerConnectionFactory?
        private var sender: RTCPeerConnection?
        private var receiver: RTCPeerConnection?
        private let sending = Side(), receiving = Side()
        private var source: RTCVideoSource?
        private var capturer: RTCVideoCapturer?
        private var sent: RTCVideoTrack?
        private var got: RTCVideoTrack?
        private var feed: Timer?
        private var frames = 0
        /// Candidates found before both sides have each other's description wait here.
        private var agreed = false
        private var forSender: [RTCIceCandidate] = [], forReceiver: [RTCIceCandidate] = []
        private var window: UIWindow?
        private let library = RTCMTLVideoView(frame: .zero)
        private let own = CameraPicture(frame: .zero)
        private let ownPictures = CameraPicture(frame: .zero)
        private let counter = Counter()

        init(lowDelay: Bool, vp8: Bool, seconds: Double) {
            self.lowDelay = lowDelay; self.vp8 = vp8; self.seconds = seconds
        }

        @MainActor func start() {
            say("CHECK camera picture: the sender " + (lowDelay ? "asks for no play-out delay (as a camera does)" : "asks for nothing about play-out delay")
                + ", " + (vp8 ? "VP8" : "H.264") + ", for \(Int(seconds)) s")
            show()
            let f = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
            factory = f
            let config = RTCConfiguration()
            config.sdpSemantics = .unifiedPlan
            let none = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            guard let a = f.peerConnection(with: config, constraints: none, delegate: sending),
                  let b = f.peerConnection(with: config, constraints: none, delegate: receiving) else {
                say("CHECK no connection could be made")
                return
            }
            sender = a; receiver = b
            sending.onCandidate = { [weak self] c in self?.candidate(c, fromSender: true) }
            receiving.onCandidate = { [weak self] c in self?.candidate(c, fromSender: false) }
            receiving.onState = { state in say("CHECK the receiving side: \(Self.name(state))") }
            receiving.onTrack = { [weak self] track in self?.arrived(track) }
            let src = f.videoSource()
            source = src
            capturer = RTCVideoCapturer(delegate: src)
            let track = f.videoTrack(with: src, trackId: "check-video")
            sent = track
            a.add(track, streamIds: ["check"])
            agree(a, b, none)
            feed = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in self?.sendFrame() }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let began = Date()
                while Date().timeIntervalSince(began) < self.seconds {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    say("CHECK \(Int(Date().timeIntervalSince(began))) s: \(self.counter.words) | the app’s view: \(self.own.report.words)"
                        + " | as pictures: \(self.ownPictures.report.words)")
                }
                say("CHECK done")
            }
        }

        private static func name(_ s: RTCPeerConnectionState) -> String {
            switch s {
            case .new: return "new"
            case .connecting: return "connecting"
            case .connected: return "connected"
            case .disconnected: return "disconnected"
            case .failed: return "failed"
            case .closed: return "closed"
            @unknown default: return "unknown"
            }
        }

        /// The three views, one under the other on a plain page over the app.
        @MainActor private func show() {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
                say("CHECK no window to show the pictures in")
                return
            }
            let w = UIWindow(windowScene: scene)
            w.windowLevel = .alert + 1
            let page = UIViewController()
            page.view.backgroundColor = .white
            w.rootViewController = page
            w.isHidden = false
            window = w
            library.videoContentMode = .scaleAspectFill
            ownPictures.picturesOnly = true
            let b = page.view.bounds
            // (Small, in the top half: the keyboard's first-time tip can cover the bottom of a new simulator's screen.)
            let width = min(b.width - 32, 214), height = (width * 9 / 16).rounded()
            var y: CGFloat = 60
            var where_: [String] = []
            let scale = scene.screen.scale
            for (name, v) in [("the library’s view", library as UIView), ("the app’s view", own), ("the app’s view, as pictures", ownPictures)] {
                let label = UILabel(frame: CGRect(x: 16, y: y, width: width, height: 20))
                label.text = name
                label.font = .systemFont(ofSize: 13, weight: .medium)
                label.textColor = .black
                page.view.addSubview(label)
                y += 22
                v.frame = CGRect(x: 16, y: y, width: width, height: height)
                v.backgroundColor = .black
                page.view.addSubview(v)
                where_.append("\(name) \(Int(16 * scale)),\(Int(y * scale)),\(Int(width * scale)),\(Int(height * scale))")
                y += height + 10
            }
            say("CHECK views (x,y,width,height in the screenshot’s pixels): " + where_.joined(separator: "; "))
        }

        /// Each side takes the other's description, then the candidates that waited.
        private func agree(_ a: RTCPeerConnection, _ b: RTCPeerConnection, _ none: RTCMediaConstraints) {
            let vp8 = self.vp8
            a.offer(for: none) { [weak self] offer, error in
                guard let offer else { DispatchQueue.main.async { say("CHECK no offer: \(error?.localizedDescription ?? "?")") }; return }
                let asked = vp8 ? RTCSessionDescription(type: .offer, sdp: Run.preferring("VP8", in: offer.sdp)) : offer
                a.setLocalDescription(asked) { e1 in
                    b.setRemoteDescription(asked) { e2 in
                        b.answer(for: none) { answer, e3 in
                            guard let answer else {
                                DispatchQueue.main.async { say("CHECK no answer: \((e1 ?? e2 ?? e3)?.localizedDescription ?? "?")") }
                                return
                            }
                            b.setLocalDescription(answer) { _ in
                                a.setRemoteDescription(answer) { e4 in
                                    DispatchQueue.main.async {
                                        if let e4 { say("CHECK the answer wasn’t taken: \(e4.localizedDescription)") }
                                        self?.haveAgreed()
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        private func haveAgreed() {
            agreed = true
            for c in forReceiver { receiver?.add(c) { _ in } }
            for c in forSender { sender?.add(c) { _ in } }
            forReceiver = []; forSender = []
        }

        private func candidate(_ c: RTCIceCandidate, fromSender: Bool) {
            if agreed {
                (fromSender ? receiver : sender)?.add(c) { _ in }
            } else if fromSender {
                forReceiver.append(c)
            } else {
                forSender.append(c)
            }
        }

        /// [codec] first among the video codecs the offer lists.
        private static func preferring(_ codec: String, in sdp: String) -> String {
            var lines = sdp.components(separatedBy: "\r\n")
            let wanted = lines.compactMap { line -> String? in
                guard line.hasPrefix("a=rtpmap:"), line.contains(" \(codec)/") else { return nil }
                return line.dropFirst("a=rtpmap:".count).split(separator: " ").first.map(String.init)
            }
            guard !wanted.isEmpty, let i = lines.firstIndex(where: { $0.hasPrefix("m=video ") }) else { return sdp }
            var parts = lines[i].components(separatedBy: " ")
            guard parts.count > 3 else { return sdp }
            let types = Array(parts[3...])
            parts = Array(parts[..<3]) + wanted.filter { types.contains($0) } + types.filter { !wanted.contains($0) }
            lines[i] = parts.joined(separator: " ")
            return lines.joined(separator: "\r\n")
        }

        private func arrived(_ track: RTCVideoTrack) {
            guard got == nil else { return }
            got = track
            track.add(counter)
            track.add(library)
            track.add(own)
            track.add(ownPictures)
            say("CHECK the picture’s track arrived")
        }

        /// A moving picture: a bright bar crossing a shaded, coloured field, 640 by 360, as the system's decoder gives
        /// its frames (two planes).
        private func sendFrame() {
            guard let source, let capturer else { return }
            frames += 1
            var made: CVPixelBuffer?
            let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                attributes as CFDictionary, &made)
            guard let pixels = made else { return }
            CVPixelBufferLockBaseAddress(pixels, [])
            if let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) {
                let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
                let p = base.assumingMemoryBound(to: UInt8.self)
                let bar = (frames * 8) % 600
                for y in 0..<360 {
                    for x in 0..<640 {
                        p[y * row + x] = (x >= bar && x < bar + 40) ? 255 : UInt8(110 + (x * 90) / 640)
                    }
                }
            }
            if let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 1) {
                let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)
                let p = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<180 {
                    for x in 0..<320 {
                        p[y * row + x * 2] = 90
                        p[y * row + x * 2 + 1] = 200
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            let stamp = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels), rotation: ._0, timeStampNs: stamp)
            source.capturer(capturer, didCapture: frame)
        }
    }
}
#endif
