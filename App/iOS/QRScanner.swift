import SwiftUI
import AVFoundation

/// The camera, reading the pairing QR code a TV shows (Settings → Phone connection on the TV).
struct QRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let c = ScannerController()
        c.onCode = onCode
        return c
    }
    func updateUIViewController(_ c: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        /// Starting and stopping go one after the other, off the main thread (a stop that overtook a start left the
        /// camera running).
        private let sessionQueue = DispatchQueue(label: "com.woodruff.family.qrscanner")
        private var preview: AVCaptureVideoPreviewLayer?
        /// Says which way up the picture goes as the iPhone or iPad is turned (left alone it stayed as for a phone held
        /// upright: sideways in landscape, as an iPad mostly is). Read as the view is laid out and turned: no observer
        /// of its own (that one was told from the camera's queue, not the main thread).
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var done = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            // Asked first, and said plainly when it's refused: the camera was opened without asking, and a refused
            // one left a black sheet that never read anything.
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                setUp()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if granted { self.setUp() } else { self.say(Self.notAllowed) }
                    }
                }
            default:
                say(Self.notAllowed)
            }
        }

        private static let notAllowed = "Woodruff isn't allowed to use the camera. Allow it in Settings → Apps → Woodruff → Camera, or paste the TV's link instead."

        /// Words in place of the camera.
        @discardableResult
        private func say(_ text: String) -> UILabel {
            let l = UILabel()
            l.text = text
            l.textColor = .white; l.numberOfLines = 0; l.textAlignment = .center
            l.frame = view.bounds.insetBy(dx: 24, dy: 24); l.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(l)
            return l
        }

        private static let busy = "The camera is in use elsewhere just now (another app on the screen with Woodruff, or a call). Make Woodruff full screen, or paste the TV's link instead."
        /// What's said while the camera is taken from the scanner (`cameraPaused`).
        private var busyNote: UILabel?

        /// The camera was taken from the scanner: said, in place of a picture that stood still or black and never read
        /// anything (an iPad with another app beside Woodruff, the camera in use by another app). Not for the app put
        /// away: nobody sees it then, and the camera comes back with the app. Told on whatever thread the camera tells.
        @objc nonisolated private func cameraPaused(_ note: Notification) {
            let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            guard raw.flatMap({ AVCaptureSession.InterruptionReason(rawValue: $0) }) != .videoDeviceNotAvailableInBackground else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.busyNote == nil, !self.done else { return }
                let l = self.say(Self.busy)
                l.backgroundColor = UIColor(white: 0, alpha: 0.6)
                self.busyNote = l
            }
        }

        /// The camera is the scanner's again.
        @objc nonisolated private func cameraBack(_ note: Notification) {
            DispatchQueue.main.async { [weak self] in
                self?.busyNote?.removeFromSuperview()
                self?.busyNote = nil
            }
        }

        /// The camera and its picture, once it may be used.
        private func setUp() {
            guard preview == nil else { return }
            guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                say("The camera isn't available. Paste the TV's link instead.")
                return
            }
            session.addInput(input)
            let out = AVCaptureMetadataOutput()
            if session.canAddOutput(out) {
                session.addOutput(out)
                out.setMetadataObjectsDelegate(self, queue: .main)
                out.metadataObjectTypes = [.qr]
            }
            // On an iPad with another app beside Woodruff, the camera is only lent to an app that asks for it.
            if session.isMultitaskingCameraAccessSupported { session.isMultitaskingCameraAccessEnabled = true }
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(cameraPaused(_:)), name: AVCaptureSession.wasInterruptedNotification, object: session)
            center.addObserver(self, selector: #selector(cameraBack(_:)), name: AVCaptureSession.interruptionEndedNotification, object: session)
            let p = AVCaptureVideoPreviewLayer(session: session)
            p.videoGravity = .resizeAspectFill
            view.layer.addSublayer(p)
            preview = p
            p.frame = view.bounds
            // The picture turns with the device: now, as it's laid out, and each time it's turned.
            let r = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: p)
            rotation = r
            turnPreview(to: r.videoRotationAngleForHorizonLevelPreview)
            sessionQueue.async { [session] in session.startRunning() }
        }

        override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
            super.viewWillTransition(to: size, with: coordinator)
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                guard let self, let r = self.rotation else { return }
                self.turnPreview(to: r.videoRotationAngleForHorizonLevelPreview)
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
            // Again here: the preview's connection may not have been there yet when the scanner was made.
            if let r = rotation { turnPreview(to: r.videoRotationAngleForHorizonLevelPreview) }
        }

        /// Turns the preview to [angle] (degrees), when the camera can show it that way up.
        private func turnPreview(to angle: CGFloat) {
            guard let c = preview?.connection, c.isVideoRotationAngleSupported(angle), c.videoRotationAngle != angle else { return }
            c.videoRotationAngle = angle
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            sessionQueue.async { [session] in session.stopRunning() }
        }

        /// Back after the sheet was pulled down a little and let go (it sprang back): the camera stopped as the pull
        /// began, and starts again. (It stood frozen, and never read the code, until the sheet was closed and opened
        /// again.) Not once a code has been read, nor before the camera is set up (`setUp` starts it then).
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            guard preview != nil, !done else { return }
            sessionQueue.async { [session] in
                if !session.isRunning { session.startRunning() }
            }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done, let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            done = true
            // The camera stops at once: the sheet closing takes a moment, and it read on meanwhile.
            sessionQueue.async { [session] in session.stopRunning() }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onCode?(code)
        }
    }
}
