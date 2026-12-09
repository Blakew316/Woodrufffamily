#if os(macOS)
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os

/// Each camera's last twenty-four seconds as real video, on the Mac that sends the family's alerts
/// (`FrameGrabber.keepsMoments`), so an event's clip is the camera's own motion at its own frame rate (up to 30 a
/// second) from a few seconds before the event to the seconds after it. With no video here, an event has its picture
/// only (there's no slideshow of pictures in its place).
///
/// `FrameGrabber.renderFrame` hands over each frame (`feed`, on WebRTC's thread: a lock and a dispatch, nothing that
/// waits); those the hardware decoder made go, at most 30 a second, to the camera's own H.264 encoder (VideoToolbox,
/// the Mac's media engine) on the camera's own serial queue, with a keyframe at least every second. The encoder makes
/// one fixed size whatever size the stream is at: Google's stream changes size often (it adapts to the bandwidth, and
/// starts small after each reconnect), and an encoder per size cut the clips into short pieces. So each frame is scaled
/// (VTPixelTransferSession, the media engine's scaler) to the camera's target: its shape snapped to 16:9, 4:3, 1:1, 3:4
/// or 9:16 when it's within 3% of one, at about 1920 × 1080's pixels. A frame already that size goes as it is. A new
/// encoder is made only when the target changes (another shape or rotation). The encoded frames are kept, compressed,
/// from a keyframe at least 24 seconds back. `clip` writes an event's stretch of them to an MP4 as they are.
///
/// Where the frames go is counted per camera and second (offered, dropped by the rate limit, by a full encoder, for
/// not being the hardware decoder's, by the encoder itself, lost, kept), and each clip's log line says it.
///
/// Limits, so nothing grows without bound:
/// - Memory: about 6 Mbit/s, so about 19 MB per camera for its 24 s and the keyframe before; never more than 24 MB
///   or 800 frames per camera, nor more than 8 cameras (192 MB at the very worst; about 65 MB for the family's six).
///   At most 8 frames per camera wait for its encoder (more are dropped, not queued), and at most 10 scaled frames
///   (3 MB each at 1080p) are made per camera; with an encoder keeping up, 1 or 2 are in use. A clip being made holds
///   its own frames (the same buffers, not copies) until it's written.
/// - CPU: scaling and encoding are the media engine's. On WebRTC's thread, per frame: three locks and, at most 30
///   times a second, a dispatch. Per encoded frame: a few reads of the sample and an append; once a second, the
///   oldest second goes. Where a hardware encoder can't be had, VideoToolbox's software one is used (logged).
/// - A camera whose frames stop has its encoder let go after 10 s and everything else after 45 s; all of it goes
///   within a couple of seconds of `keepsMoments` going false.
enum CameraRecorder {
    /// Frames a second, at most.
    static let fps: Double = 30
    /// A keyframe at least this often (the encoder's own setting; one is asked for if it's late by a fifth more).
    static let keyEvery: Double = 1
    /// How far back the video goes (from a keyframe at or before then).
    static let span: Double = 24
    /// The most kept per camera, whatever the span.
    static let maxBytes = 24_000_000
    static let maxFrames = 800
    /// The most cameras recorded at once.
    static let maxCameras = 8
    /// The fewest seconds worth a clip: under that, the slideshow.
    static let fewestSeconds: Double = 2
    /// The encoder's picture has about this many pixels, whatever the stream's size (1920 × 1080).
    static let pixels = 1920 * 1080
    /// Frames handed to a camera's encoder and not yet back, at most.
    fileprivate static let maxInFlight = 8
    /// Scaled frames made per camera, at most (those in use come back to be used again).
    fileprivate static let maxScaled = 10
    /// A second player for the same camera (one replacing another) is recorded once the first's frames have stopped
    /// this long.
    fileprivate static let handOver: Double = 1
    /// Frames stopped this long: the encoder goes (made again with the next frame).
    fileprivate static let pauseAfter: Double = 10
    /// Frames stopped this long: everything kept for the camera goes.
    fileprivate static let freeAfter: Double = 45
    /// An encoder that has given nothing back for this long while frames wait for it is made again.
    fileprivate static let stuckAfter: Double = 4
    /// How often each camera's recorder looks at the above.
    fileprivate static let sweepEvery: Double = 2
    /// An encoder that can't be made, or keeps failing, is tried again after this long, twice that the next time, and
    /// so on up to five minutes.
    fileprivate static let retryAfter: Double = 10
    fileprivate static let retryAtMost: Double = 300
    /// The clip's clock: 600 a second (QuickTime's usual for video; every common frame rate is a whole number of it).
    fileprivate static let timescale: CMTimeScale = 600
    /// How long after the clip's end it waits for the encoder's last frames.
    fileprivate static let settle: Double = 1
    /// The longest it waits for a clip's end to come, and the longest clip.
    fileprivate static let maxWait: Double = 30
    fileprivate static let maxWindow: Double = 60
    /// A pause in the stream longer than this (a reconnect) ends a stretch: the clip is the longest stretch, and the
    /// frame after a pause is made a keyframe so the next stretch starts at once.
    fileprivate static let maxGap: Double = 2

    fileprivate static let log = Logger(subsystem: "com.woodruff.family", category: "camera")

    // MARK: Fed by the stream

    /// One frame of [camera]'s stream, from [source] (its `FrameGrabber`), on WebRTC's thread: [pixels] is the
    /// hardware decoder's picture, nil for one it didn't make (only counted). Never waits: a frame the encoder has no
    /// room for is dropped.
    static func feed(_ pixels: CVPixelBuffer?, rotation: Int, stamp: Int32? = nil, camera: String, source: AnyObject) {
        guard FrameGrabber.keepsMoments, !camera.isEmpty, let recorder = recorder(for: camera, create: true) else { return }
        recorder.take(pixels, rotation: rotation, at: Clock.now(), stamp: stamp.map { UInt32(bitPattern: $0) }, wall: Date(),
                      from: ObjectIdentifier(source))
    }

    // MARK: An event's clip

    /// [camera]'s video from the last keyframe at or before [from] to [to], as an MP4 at [file], and how long it is
    /// ([name] is the camera's, for the log). It waits until [to] has passed (and a second more, for the encoder's last
    /// frames). The frames from before the wait are taken first, so none of them can age out while it waits. nil (and
    /// nothing at [file]) when there's no video of it: the camera isn't recorded here, or under `fewestSeconds` of it
    /// was kept; the slideshow then.
    static func clip(camera: String, name: String? = nil, from: Date, to: Date, file: URL) async -> (url: URL, seconds: Double)? {
        let length = to.timeIntervalSince(from)
        guard length > 0, length <= maxWindow, let recorder = recorder(for: camera, create: false) else { return nil }
        let label = name ?? short(camera)
        let early = recorder.frames(from: from, to: to)
        let wait = to.timeIntervalSinceNow + settle
        if wait.isFinite, wait > 0 { try? await Task.sleep(nanoseconds: UInt64(min(wait, maxWait) * 1_000_000_000)) }
        let late = recorder.frames(from: from, to: to)
        let counted = recorder.counted(from: from, to: to)
        let all = Cut.merge(early, late)
        guard let run = Cut.pick(all, atLeast: fewestSeconds, maxGap: maxGap), let first = run.first else {
            let kept = Cut.runs(all, maxGap: maxGap).map { Cut.seconds($0) }.max() ?? 0
            let line = Report.none(kept: kept, tally: counted.tally, over: counted.seconds)
            CameraRecorder.log.notice("camera video for \(label, privacy: .public): \(line, privacy: .public)")
            return nil
        }
        guard let made = await write(run, to: file) else { return nil }
        let line = Report.clip(width: first.width, height: first.height, frames: run.count, seconds: made.seconds,
                               nominal: made.nominal, tally: counted.tally, over: counted.seconds)
        CameraRecorder.log.notice("camera video for \(label, privacy: .public): \(line, privacy: .public)")
        return (file, made.seconds)
    }

    /// [run] (one shape, from a keyframe, in decode order) as an MP4 at [file], as it was encoded: its length in
    /// seconds and the frame rate it's written at (nil: each frame at its own time), or nil (and no file) when it
    /// couldn't be written.
    private static func write(_ run: [RecordedFrame], to file: URL) async -> (seconds: Double, nominal: Double?)? {
        guard let first = run.first, let last = run.last else { return nil }
        let times = run.map { $0.time }
        // Each frame at the slot nearest its own time on the stream's frame rate (30, 15, …), so players show that
        // rate (a passthrough track has no setting for it: it's read from the frames' times); each at its own time
        // when they don't fit one closely.
        let nominal = Cut.nominalRate(times, scale: Double(timescale))
        let ticks = Cut.ticks(times, scale: Double(timescale), fps: nominal)
        guard ticks.count == run.count, let end = ticks.last else { return nil }
        let length = Double(end.start + end.length) / Double(timescale)
        // Retimed to start at zero, each frame lasting until the next (copies share the frames' data). Should a copy
        // fail or lose its keyframe mark, the frames go as they are, the film starting at the first one's time.
        var buffers: [CMSampleBuffer] = []
        buffers.reserveCapacity(run.count)
        var retimed = true
        for (frame, tick) in zip(run, ticks) {
            let at = CMTime(value: tick.start, timescale: timescale)
            var timing = CMSampleTimingInfo(duration: CMTime(value: tick.length, timescale: timescale), presentationTimeStamp: at, decodeTimeStamp: at)
            var copy: CMSampleBuffer?
            guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: frame.buffer, sampleTimingEntryCount: 1,
                                                        sampleTimingArray: &timing, sampleBufferOut: &copy) == noErr,
                  let copy, isKey(copy) == frame.isKey else {
                retimed = false
                break
            }
            buffers.append(copy)
        }
        let start: CMTime, finish: CMTime
        if retimed {
            start = .zero
            finish = CMTime(value: end.start + end.length, timescale: timescale)
        } else {
            buffers = run.map { $0.buffer }
            start = CMSampleBufferGetPresentationTimeStamp(first.buffer)
            finish = CMTimeAdd(CMSampleBufferGetPresentationTimeStamp(last.buffer), CMTime(value: end.length, timescale: timescale))
            guard start.isValid, start.isNumeric, finish.isValid, finish.isNumeric else { return nil }
        }

        try? FileManager.default.removeItem(at: file)
        guard let writer = try? AVAssetWriter(outputURL: file, fileType: .mp4) else { return nil }
        // Its index first, so a phone can start it before it has all of it.
        writer.shouldOptimizeForNetworkUse = true
        // As it was encoded (no settings: passthrough), in the format the encoder made (checked as H.264 video when kept).
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: first.format)
        input.expectsMediaDataInRealTime = false
        // The track's clock, the frames' own (set before writing starts, as it must be).
        input.mediaTimeScale = timescale
        if first.rotation % 360 != 0 { input.transform = CGAffineTransform(rotationAngle: CGFloat(first.rotation) * .pi / 180) }
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        writer.startSession(atSourceTime: start)
        var appended = 0
        for buffer in buffers {
            // The writer takes a few at a time (at most about two seconds' wait for each).
            var waits = 0
            while !input.isReadyForMoreMediaData, writer.status == .writing, waits < 400 {
                try? await Task.sleep(nanoseconds: 5_000_000)
                waits += 1
            }
            guard writer.status == .writing, input.isReadyForMoreMediaData, input.append(buffer) else { break }
            appended += 1
        }
        guard appended == buffers.count else {
            let why = writer.error.map { $0.localizedDescription } ?? "the writer wasn't ready"
            let done = appended, total = buffers.count
            CameraRecorder.log.notice("camera video: couldn't write a clip (\(done, privacy: .public) of \(total, privacy: .public) frames: \(why, privacy: .public))")
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: finish)
        await writer.finishWriting()
        guard writer.status == .completed else {
            let why = writer.error.map { $0.localizedDescription } ?? "status \(writer.status.rawValue)"
            CameraRecorder.log.notice("camera video: couldn't finish a clip (\(why, privacy: .public))")
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return (length, retimed ? nominal : nil)
    }

    // MARK: The cameras recorded

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var recorders: [String: Recorder] = [:]

    private static func recorder(for camera: String, create: Bool) -> Recorder? {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let r = recorders[camera] { return r }
        guard create, recorders.count < maxCameras else { return nil }
        let r = Recorder(camera: camera)
        recorders[camera] = r
        r.start()
        return r
    }

    /// [recorder] has let everything go: the next frame for its camera starts a new one.
    fileprivate static func forget(_ recorder: Recorder) {
        registryLock.lock()
        if recorders[recorder.camera] === recorder { recorders[recorder.camera] = nil }
        registryLock.unlock()
    }

    /// The end of a camera's id, for the log.
    fileprivate static func short(_ camera: String) -> String { String(camera.suffix(6)) }

    /// Whether [buffer]'s frame is a keyframe (one without the "not sync" mark; that's the default).
    fileprivate static func isKey(_ buffer: CMSampleBuffer) -> Bool {
        guard let all = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[String: Any]],
              let first = all.first else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync as String] as? Bool) ?? false)
    }

    /// The monotonic clock (seconds since the Mac started; it doesn't jump when the wall clock is set).
    fileprivate enum Clock {
        static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
        /// [date] on the monotonic clock.
        static func at(_ date: Date) -> Double { now() + date.timeIntervalSinceNow }
    }

    /// The average bit rate for a [width] by [height] picture: about 6 Mbit/s for 1080p (24 seconds of it is 19 MB,
    /// inside `maxBytes`). It was 3.5: a face in the clip, or in a picture taken from it, came out in blocks.
    fileprivate static func bitRate(width: Int, height: Int) -> Int {
        Int(min(max(Double(width) * Double(height) * 3.0, 500_000), 7_000_000))
    }
}

/// One encoded frame as the ring keeps it.
fileprivate struct RecordedFrame: CameraRecorderSample {
    let buffer: CMSampleBuffer
    let format: CMFormatDescription
    let time: Double
    let wall: Date
    let isKey: Bool
    let bytes: Int
    var shape: Int
    let rotation: Int
    /// The encoder's picture size.
    let width: Int
    let height: Int
    var seq: Int
}

/// One camera's encoder and its kept video. `take` is called on WebRTC's thread, the scaler and encoder are driven
/// on [queue], and the encoder hands frames back on a thread of its own; [lock] guards what they share. It's never
/// held while calling into VideoToolbox (whose handler may be called before the call returns, and takes it).
fileprivate final class Recorder: @unchecked Sendable {
    let camera: String
    private let queue: DispatchQueue

    // Shared (with [lock] held).
    private let lock = NSLock()
    private var ring = CameraRecorder.Ring<RecordedFrame>(span: CameraRecorder.span, maxBytes: CameraRecorder.maxBytes,
                                                          maxCount: CameraRecorder.maxFrames)
    private var gate = CameraRecorder.Gate(fps: CameraRecorder.fps)
    /// Each frame's time by the camera's clock (`Pace`).
    private var pace = CameraRecorder.Pace()
    /// Where the frames went, per second of the last forty.
    private var book = CameraRecorder.TallyBook(seconds: 40)
    /// Frames dispatched to [queue] and not yet handed to the encoder, and handed to it and not yet back.
    private var queued = 0
    private var pending = 0
    /// Bumped with each encoder made or let go: what an older one still hands back is left out.
    private var generation = 0
    /// Bumped with each encoder made and each change of format: a clip is made of one shape.
    private var shape = 0
    private var lastFormat: CMFormatDescription?
    private var lastFrameAt: Double
    private var lastOutputAt: Double
    private var lastKeyAt = -Double.infinity
    private var owner: ObjectIdentifier?
    private var retired = false
    /// Frames the encoder handed back as failed, in a row: at 5 it's made again (as after the Mac wakes, when an
    /// encoder can fail every frame).
    private var outputErrors = 0
    /// A frame has come back and been kept since [queue] last looked: the encoder works (its retries start short again).
    private var delivered = false

    // Only on [queue].
    private var session: VTCompressionSession?
    /// The encoder's picture: its size and rotation.
    private var target: CameraRecorder.Target?
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolFormat: OSType = 0
    private var poolWidth = 0
    private var poolHeight = 0
    private var lastTime = -Double.infinity
    private var askedKeyAt = -Double.infinity
    private var failures = 0
    private var nextTry = -Double.infinity
    private var retryDelay = CameraRecorder.retryAfter

    init(camera: String) {
        self.camera = camera
        queue = DispatchQueue(label: "com.woodruff.family.camera-recorder", qos: .userInitiated, autoreleaseFrequency: .workItem)
        let now = CameraRecorder.Clock.now()
        lastFrameAt = now
        lastOutputAt = now
    }

    deinit {
        // Let go before this always (`endSession`); this is in case.
        if let s = session { VTCompressionSessionInvalidate(s) }
        if let t = transfer { VTPixelTransferSessionInvalidate(t) }
    }

    func start() {
        queue.asyncAfter(deadline: .now() + CameraRecorder.sweepEvery) { [weak self] in self?.sweep() }
    }

    /// The kept frames for a clip from [from] to [to] (`Ring.window`).
    func frames(from: Date, to: Date) -> [RecordedFrame] {
        lock.lock()
        defer { lock.unlock() }
        return ring.window(from: from, to: to)
    }

    /// Where the frames went from [from] to [to], and over how many seconds.
    func counted(from: Date, to: Date) -> (tally: CameraRecorder.Tally, seconds: Int) {
        let a = CameraRecorder.Clock.at(from), b = CameraRecorder.Clock.at(to)
        lock.lock()
        defer { lock.unlock() }
        return book.total(from: a, to: b)
    }

    /// Counts a frame of [time] (the monotonic clock) under [key].
    private func note(_ key: WritableKeyPath<CameraRecorder.Tally, Int>, at time: Double) {
        lock.lock()
        book.count(key, at: time)
        lock.unlock()
    }

    /// On WebRTC's thread: the frame goes to the encoder if it's due (at most 30 a second) and there's room. [now]: when
    /// it came; [stamp]: its RTP time stamp (`Pace`).
    func take(_ pixels: CVPixelBuffer?, rotation: Int, at now: Double, stamp: UInt32?, wall: Date, from source: ObjectIdentifier) {
        lock.lock()
        guard !retired else { lock.unlock(); return }
        book.count(\.offered, at: now)
        // One stream per camera: another player's frames for it (one taking over from another) wait until the first's stop.
        if let owner, owner != source, now - lastFrameAt < CameraRecorder.handOver {
            book.count(\.otherPlayer, at: now)
            lock.unlock()
            return
        }
        if owner != source { pace.restart() }
        owner = source
        lastFrameAt = now
        // Its time as the camera took it (every frame's, so the camera's clock is followed through those not taken).
        let taken = pace.time(stamp: stamp, came: now)
        guard let pixels else {
            book.count(\.notHardware, at: now)
            lock.unlock()
            return
        }
        if !gate.wouldAdmit(taken) {
            book.count(\.gate, at: now)
            lock.unlock()
            return
        }
        if queued + pending >= CameraRecorder.maxInFlight {
            book.count(\.inFlight, at: now)
            lock.unlock()
            return
        }
        _ = gate.admit(taken)
        queued += 1
        lock.unlock()
        queue.async { [weak self] in self?.encode(pixels, rotation: rotation, at: taken, wall: wall) }
    }

    /// On [queue].
    private func encode(_ pixels: CVPixelBuffer, rotation: Int, at time: Double, wall: Date) {
        lock.lock()
        queued = max(0, queued - 1)
        let gone = retired, keyAt = lastKeyAt, broken = outputErrors >= 5, works = delivered
        if broken { outputErrors = 0 }
        delivered = false
        lock.unlock()
        if works { retryDelay = CameraRecorder.retryAfter }
        guard !gone else { endSession(); return }
        if broken, session != nil {
            endSession()
            let delay = backOff(at: time)
            CameraRecorder.log.notice("camera video for \(CameraRecorder.short(self.camera), privacy: .public): the encoder failed frame after frame, starting it again in \(delay, privacy: .public) s")
            note(\.lost, at: time)
            return
        }
        // Each frame's time must be later than the one before (the encoder's rule).
        guard time > lastTime else { note(\.lost, at: time); return }
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        guard w >= 16, h >= 16, w <= 8192, h <= 8192 else { note(\.lost, at: time); return }
        // The encoder's size stays whatever the stream's size: a new encoder only for another shape or rotation.
        let want = CameraRecorder.Target.of(width: w, height: h, rotation: rotation, keeping: target, pixels: CameraRecorder.pixels)
        if session == nil || want != target {
            endSession()
            guard time >= nextTry else { note(\.lost, at: time); return }
            guard let made = Self.makeSession(width: want.width, height: want.height) else {
                let delay = backOff(at: time)
                CameraRecorder.log.notice("camera video for \(CameraRecorder.short(self.camera), privacy: .public): no H.264 encoder for \(want.width, privacy: .public)x\(want.height, privacy: .public), trying again in \(delay, privacy: .public) s")
                note(\.lost, at: time)
                return
            }
            session = made.session
            target = want
            askedKeyAt = -Double.infinity
            failures = 0
            lock.lock()
            generation += 1
            shape += 1
            pending = 0
            lastFormat = nil
            lastOutputAt = time
            lock.unlock()
            let rate = String(format: "%.1f", Double(CameraRecorder.bitRate(width: want.width, height: want.height)) / 1_000_000)
            CameraRecorder.log.notice("camera video for \(CameraRecorder.short(self.camera), privacy: .public): recording \(want.width, privacy: .public)x\(want.height, privacy: .public) at \(rate, privacy: .public) Mbit/s (\(made.hardware ? "hardware" : "software", privacy: .public) encoder), the stream \(w, privacy: .public)x\(h, privacy: .public)")
        }
        guard let session, let target else { note(\.lost, at: time); return }
        // The stream's picture at the encoder's size (as it is when it's that size already).
        let picture: CVPixelBuffer
        if w == target.width, h == target.height {
            picture = pixels
        } else {
            guard let scaled = scaled(pixels, width: target.width, height: target.height) else { note(\.lost, at: time); return }
            picture = scaled
        }
        let gap = time - lastTime
        lastTime = time
        // A keyframe is asked for when the encoder's own is late, and after a pause (the next stretch starts at once).
        var properties: CFDictionary?
        if time - max(askedKeyAt, keyAt) >= CameraRecorder.keyEvery * 1.2 || gap > CameraRecorder.maxGap {
            askedKeyAt = time
            properties = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
        }
        lock.lock()
        pending += 1
        let gen = generation
        lock.unlock()
        let size = (width: target.width, height: target.height)
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: picture,
                                                     presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 90_000),
                                                     duration: .invalid, frameProperties: properties, infoFlagsOut: nil,
                                                     outputHandler: { [weak self] result, flags, sample in
            self?.encoded(result, flags, sample, generation: gen, time: time, wall: wall, rotation: rotation, size: size)
        })
        guard status != noErr else { failures = 0; return }
        lock.lock()
        if gen == generation { pending = max(0, pending - 1) }
        book.count(\.lost, at: time)
        lock.unlock()
        failures += 1
        if status == kVTInvalidSessionErr || failures >= 5 {
            endSession()
            let delay = backOff(at: time)
            CameraRecorder.log.notice("camera video for \(CameraRecorder.short(self.camera), privacy: .public): the encoder failed (\(Int(status), privacy: .public)), starting it again in \(delay, privacy: .public) s")
        }
    }

    /// On [queue]: [source] scaled to [width] by [height] (the media engine's scaler, into a buffer of a pool of the
    /// source's own format), or nil.
    private func scaled(_ source: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        let format = CVPixelBufferGetPixelFormatType(source)
        if pool == nil || poolFormat != format || poolWidth != width || poolHeight != height {
            pool = Self.makePool(format: format, width: width, height: height)
            poolFormat = format
            poolWidth = width
            poolHeight = height
        }
        if transfer == nil { transfer = Self.makeTransfer() }
        guard let pool, let transfer else { return nil }
        // No more than [maxScaled] made: one past that waits for one to come back (the frame is dropped).
        let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: CameraRecorder.maxScaled] as CFDictionary
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, aux, &out) == kCVReturnSuccess, let out,
              VTPixelTransferSessionTransferImage(transfer, from: source, to: out) == noErr else { return nil }
        return out
    }

    /// On [queue]: no new encoder until a while from [time] (longer each time in a row); how long, in seconds.
    private func backOff(at time: Double) -> Int {
        let delay = retryDelay
        nextTry = time + delay
        retryDelay = min(delay * 2, CameraRecorder.retryAtMost)
        return Int(delay)
    }

    /// On the encoder's thread (or [queue], before the encode call returns): a frame back from the encoder, kept.
    private func encoded(_ status: OSStatus, _ flags: VTEncodeInfoFlags, _ sample: CMSampleBuffer?, generation gen: Int,
                         time: Double, wall: Date, rotation: Int, size: (width: Int, height: Int)) {
        let now = CameraRecorder.Clock.now()
        // What's needed of it, read before the lock is taken.
        var frame: RecordedFrame?
        if status == noErr, let sample, CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) == 1,
           let format = CMSampleBufferGetFormatDescription(sample),
           CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video, CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264 {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if pts.isValid, pts.isNumeric, pts.seconds.isFinite {
                frame = RecordedFrame(buffer: sample, format: format, time: pts.seconds, wall: wall, isKey: CameraRecorder.isKey(sample),
                                      bytes: max(0, CMSampleBufferGetTotalSampleSize(sample)), shape: 0, rotation: rotation,
                                      width: size.width, height: size.height, seq: 0)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !retired else {
            book.count(\.lost, at: time)
            return
        }
        pending = max(0, pending - 1)
        lastOutputAt = now
        outputErrors = status == noErr ? 0 : outputErrors + 1
        guard var frame else {
            if flags.contains(.frameDropped) {
                // The encoder chose to drop it: nothing after it needs it.
                book.count(\.encoder, at: time)
            } else {
                // A frame lost: nothing more is kept until the next keyframe, since what follows may need it.
                book.count(\.lost, at: time)
                ring.breakChain()
            }
            return
        }
        if let last = lastFormat, !(last === frame.format || CMFormatDescriptionEqual(last, otherFormatDescription: frame.format)) { shape += 1 }
        lastFormat = frame.format
        frame.shape = shape
        if frame.isKey { lastKeyAt = frame.time }
        if ring.append(frame, now: now) {
            delivered = true
            book.count(\.kept, at: time)
        } else {
            book.count(\.lost, at: time)
        }
    }

    /// On [queue]: the encoder and its scaler go (what it still hands back is left out).
    private func endSession() {
        lock.lock()
        generation += 1
        pending = 0
        outputErrors = 0
        lock.unlock()
        if let t = transfer {
            transfer = nil
            VTPixelTransferSessionInvalidate(t)
        }
        pool = nil
        guard let s = session else { return }
        session = nil
        target = nil
        VTCompressionSessionInvalidate(s)
    }

    /// On [queue], every couple of seconds: lets the encoder go when frames have stopped (or it's stuck), and
    /// everything when they've stopped for long or the video isn't kept any more.
    private func sweep() {
        let now = CameraRecorder.Clock.now()
        let on = FrameGrabber.keepsMoments
        lock.lock()
        let quiet = now - lastFrameAt
        // Stuck: frames are coming and waiting for it, and nothing has come back for a while.
        let stuck = pending > 0 && quiet < 1 && now - lastOutputAt > CameraRecorder.stuckAfter
        let free = !on || quiet > CameraRecorder.freeAfter
        if free {
            retired = true
            ring.removeAll()
        }
        lock.unlock()
        if free {
            endSession()
            CameraRecorder.forget(self)
            CameraRecorder.log.notice("camera video for \(CameraRecorder.short(self.camera), privacy: .public): stopped (\(on ? "no frames for a while" : "not kept on this Mac", privacy: .public))")
            return
        }
        if session != nil, quiet > CameraRecorder.pauseAfter || stuck {
            if stuck { CameraRecorder.log.notice("camera video for \(CameraRecorder.short(self.camera), privacy: .public): the encoder gave nothing back, starting it again") }
            endSession()
        }
        queue.asyncAfter(deadline: .now() + CameraRecorder.sweepEvery) { [weak self] in self?.sweep() }
    }

    /// An H.264 encoder for [width] by [height] pictures: the hardware's, else the software one.
    private static func makeSession(width: Int, height: Int) -> (session: VTCompressionSession, hardware: Bool)? {
        guard width >= 64, height >= 64, width <= 4096, height <= 4096 else { return nil }
        for hardware in [true, false] {
            let spec: [String: Any] = hardware
                ? [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
                : [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true]
            var made: VTCompressionSession?
            let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                                                    codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary,
                                                    imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
                                                    refcon: nil, compressionSessionOut: &made)
            guard status == noErr, let session = made else { continue }
            guard configure(session, width: width, height: height) else {
                VTCompressionSessionInvalidate(session)
                continue
            }
            return (session, hardware)
        }
        return nil
    }

    /// Real time, no reordering, a keyframe every second, a bit rate for the size. False when frames could come back
    /// reordered (the ring and the clip's timing take decode order for presentation order).
    private static func configure(_ session: VTCompressionSession, width: Int, height: Int) -> Bool {
        func put(_ key: CFString, _ value: CFTypeRef?) -> Bool { VTSessionSetProperty(session, key: key, value: value) == noErr }
        guard put(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse) else { return false }
        let rate = CameraRecorder.bitRate(width: width, height: height)
        _ = put(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        _ = put(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        _ = put(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: CameraRecorder.keyEvery))
        _ = put(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: Int(CameraRecorder.fps * CameraRecorder.keyEvery)))
        _ = put(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: CameraRecorder.fps))
        _ = put(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: rate))
        // At most three times the average in any one second (bytes, then seconds): loose, so the encoder doesn't drop
        // frames to keep to it.
        _ = put(kVTCompressionPropertyKey_DataRateLimits, [NSNumber(value: rate * 3 / 8), NSNumber(value: 1)] as CFArray)
        _ = VTCompressionSessionPrepareToEncodeFrames(session)
        return true
    }

    /// A pool of IOSurface-backed [format] buffers of [width] by [height], for the scaled frames.
    private static func makePool(format: OSType, width: Int, height: Int) -> CVPixelBufferPool? {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var made: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &made) == kCVReturnSuccess else { return nil }
        return made
    }

    /// The media engine's scaler (whole picture to whole picture, the default).
    private static func makeTransfer() -> VTPixelTransferSession? {
        var made: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &made) == noErr, let made else { return nil }
        _ = VTSessionSetProperty(made, key: kVTPixelTransferPropertyKey_RealTime, value: kCFBooleanTrue)
        return made
    }
}

// MARK: - The ring, in plain Swift
// Nothing below uses an Apple framework: a test rig builds it alone on Linux, with stand-in frames.

/// What the ring needs of one encoded frame.
protocol CameraRecorderSample {
    /// Its presentation time, in seconds of the monotonic clock (later for each frame).
    var time: Double { get }
    /// When it came, by the wall clock (an event's time is in that).
    var wall: Date { get }
    /// Whether it's a keyframe: one a player can start from.
    var isKey: Bool { get }
    /// Its size, compressed.
    var bytes: Int { get }
    /// The encoder and format it's from: a clip is made of one only.
    var shape: Int { get }
    /// Its number in the ring, set by the ring: one more than the frame kept before it, so a gap shows.
    var seq: Int { get set }
}

extension CameraRecorder {
    /// A camera's last [span] seconds of encoded frames, oldest first. It always starts at a keyframe and holds no
    /// frame that couldn't be decoded (after a lost frame or a new shape, nothing until the next keyframe); it reaches
    /// back at least [span] when it has that much (from the keyframe at or before then), and never holds more than
    /// [maxBytes] or [maxCount].
    struct Ring<S: CameraRecorderSample> {
        let span: Double
        let maxBytes: Int
        let maxCount: Int
        private(set) var samples: [S] = []
        private(set) var bytes = 0
        private var nextSeq = 0
        private var needKey = true

        init(span: Double, maxBytes: Int, maxCount: Int) {
            self.span = span
            self.maxBytes = maxBytes
            self.maxCount = maxCount
        }

        /// [sample] kept, if it can be (true), and what's too old let go, [now] being the monotonic clock's time.
        @discardableResult
        mutating func append(_ sample: S, now: Double) -> Bool {
            var s = sample
            guard s.time.isFinite, s.bytes >= 0 else { needKey = true; return false }
            if let last = samples.last {
                if s.time <= last.time { needKey = true; return false }
                if s.shape != last.shape { needKey = true }
            }
            guard s.isKey || !needKey else { return false }
            needKey = false
            s.seq = nextSeq
            nextSeq += 1
            samples.append(s)
            bytes += s.bytes
            trim(now: now)
            return true
        }

        /// A frame was lost: nothing more is kept until the next keyframe.
        mutating func breakChain() { needKey = true }

        mutating func removeAll() {
            samples = []
            bytes = 0
            needKey = true
        }

        /// Whole keyframe-to-keyframe stretches go from the front while the next one starts at or before [span] ago,
        /// or while there's too much.
        mutating func trim(now: Double) {
            let oldest = now - span
            while samples.count > 1 {
                let over = bytes > maxBytes || samples.count > maxCount
                var next: Int?
                var i = 1
                while i < samples.count {
                    if samples[i].isKey { next = i; break }
                    i += 1
                }
                guard let cut = next else {
                    // One keyframe's stretch too large to keep (an encoder that stopped making keyframes): all of it
                    // goes, and the ring starts again at the next keyframe.
                    if over { removeAll() }
                    return
                }
                guard over || samples[cut].time <= oldest else { return }
                var dropped = 0
                for k in 0..<cut { dropped += samples[k].bytes }
                bytes -= dropped
                samples.removeFirst(cut)
            }
            if bytes > maxBytes { removeAll() }
        }

        /// The frames for a clip from [from] to [to] (wall clock): from the last keyframe at or before [from] (the
        /// first kept, when the ring starts later) to the last frame at or before [to].
        func window(from: Date, to: Date) -> [S] {
            guard to > from else { return [] }
            var begin: Int?
            for i in samples.indices where samples[i].isKey {
                if samples[i].wall <= from {
                    begin = i
                } else {
                    if begin == nil { begin = i }
                    break
                }
            }
            guard let start = begin else { return [] }
            var out: [S] = []
            var i = start
            while i < samples.count, samples[i].wall <= to {
                out.append(samples[i])
                i += 1
            }
            // Nothing from the window itself (the stream stopped before it): nothing.
            guard let last = out.last, last.wall >= from else { return [] }
            return out
        }
    }

    /// A frame's time by the camera's own clock (its RTP time stamp, 90,000 a second, from when the picture was
    /// taken), on this Mac's monotonic clock. Frames come over the network unevenly (late, then several at once):
    /// timed as they came, the gate let only some of a burst through (a fifth of a 30 fps stream's frames went) and a
    /// clip's frames didn't fit its frame rate's slots, so it played in jerks. Timed as they were taken, every frame of
    /// a stream at 30 a second or under is kept, as evenly as it was taken.
    ///
    /// The camera's clock is set against this Mac's at the first frame, and again after a jump (the stream started
    /// again) or another player's frames (`restart`). A frame without a time stamp (0) is timed as it came. Frames are
    /// then timed by the camera's clock alone, as evenly as they were taken, while that's within `ahead` before they
    /// came and `behind` after (the first frame may have come late: a stream's first frames often come all at once;
    /// a camera's clock may run a little slower or faster than this Mac's). Beyond those it's moved towards them a
    /// little each frame (`catchUp`), at once only when a frame would be timed far ahead. A frame is never timed at or
    /// before the one before. (Nothing compares these times with when frames came but this: a clip is chosen by the
    /// wall clock of when they came.)
    struct Pace {
        /// A step between two frames' time stamps longer than this (or back) is a new stream's clock.
        static let jump: Double = 2
        /// How far a frame may be timed before it came...
        static let ahead: Double = 1
        /// ...and after it, with nothing wrong.
        static let behind: Double = 1
        /// How far the clock moves each frame, past those: unseen in a clip (the gate and a clip's slots allow more).
        static let catchUp: Double = 0.002

        private var lastStamp: UInt32?
        /// The camera's seconds since its clock was set, and this Mac's time then.
        private var taken: Double = 0
        private var offset: Double = 0
        private var last = -Double.infinity

        /// The next frame's clock is set afresh (another player's frames: another stream's clock).
        mutating func restart() { lastStamp = nil }

        /// The time of a frame stamped [stamp] that came at [now].
        mutating func time(stamp: UInt32?, came now: Double) -> Double {
            guard now.isFinite else { return now }
            var t = now
            if let stamp, stamp != 0 {
                var step = -1.0
                if let previous = lastStamp { step = Double(Int32(bitPattern: stamp &- previous)) / 90_000 }
                if step >= 0, step < Self.jump {
                    taken += step
                } else {
                    taken = 0
                    offset = now
                }
                lastStamp = stamp
                t = offset + taken
                let early = t - now
                if early > 2 * Self.ahead {
                    // Far ahead (the first frame came seconds late): to `ahead`, at once.
                    offset -= early - Self.ahead
                    t -= early - Self.ahead
                } else if early > Self.ahead {
                    let back = min(early - Self.ahead, Self.catchUp)
                    offset -= back
                    t -= back
                } else if -early > Self.behind {
                    let up = min(-early - Self.behind, Self.catchUp)
                    offset += up
                    t += up
                }
            } else {
                lastStamp = nil
            }
            if t <= last { t = last + 0.001 }
            last = t
            return t
        }
    }

    /// At most [fps] frames a second of a stream's, evenly: frames on a grid one interval apart, each let through
    /// up to 0.4 of an interval early, the grid starting again (at the frame, less that) when it has fallen more than
    /// an interval behind, after a pause or a slower stretch, so there's no burst to catch up. A stream at or under
    /// [fps] keeps every frame, even with its frames 0.4 of an interval early or late; a faster one keeps [fps] a
    /// second on average.
    ///
    /// The grid moves towards a frame a little early by up to a thousandth of an interval each time, so a stream of
    /// [fps] by a camera's clock a little fast of this Mac's (`Pace`) keeps every frame rather than one every few
    /// minutes going.
    struct Gate {
        /// How far the grid moves towards an early frame, at most, in intervals.
        static let creep: Double = 0.001
        let interval: Double
        let slack: Double
        private var due: Double?

        init(fps: Double) {
            interval = 1 / max(fps, 1)
            slack = interval * 0.4
            due = nil
        }

        /// Whether a frame at [t] would be let through (nothing changes).
        func wouldAdmit(_ t: Double) -> Bool {
            guard t.isFinite else { return false }
            if let due, t < due - slack { return false }
            return true
        }

        mutating func admit(_ t: Double) -> Bool {
            guard wouldAdmit(t) else { return false }
            var base = due ?? t
            if base < t - interval {
                base = t - slack
            } else if t < base {
                base -= min(base - t, interval * Self.creep)
            }
            due = base + interval
            return true
        }
    }

    /// The encoder's picture for a stream: its shape and rotation, at about [pixels] pixels.
    struct Target: Equatable {
        let width: Int
        let height: Int
        let rotation: Int

        /// The shapes a picture is snapped to when it's within 3% of one (width, height).
        static let shapes: [(Int, Int)] = [(16, 9), (4, 3), (1, 1), (3, 4), (9, 16)]
        static let snap = 0.03

        /// The target for a [width] by [height] frame at [rotation]: [current] when the frame's shape is within 3% of
        /// it at the same rotation (a stream that changes size keeps its encoder); else the nearest standard shape
        /// within 3%, else the frame's own, at about [pixels] pixels, even sides, 64 to 4096 each.
        static func of(width: Int, height: Int, rotation: Int, keeping current: Target?, pixels: Int) -> Target {
            let w = max(width, 1), h = max(height, 1)
            let aspect = Double(w) / Double(h)
            if let c = current, c.rotation == rotation, c.width > 0, c.height > 0,
               abs(aspect / (Double(c.width) / Double(c.height)) - 1) <= snap {
                return c
            }
            let area = Double(max(pixels, 64 * 64))
            var best: (Int, Int)?
            var nearest = Double.infinity
            for (p, q) in shapes {
                let off = abs(aspect / (Double(p) / Double(q)) - 1)
                if off <= snap, off < nearest {
                    best = (p, q)
                    nearest = off
                }
            }
            if let shape = best {
                let (p, q) = shape
                // Whole units of the shape, so it's exact; an even unit when a side would be odd.
                var unit = Int((area / Double(p * q)).squareRoot().rounded())
                if (p % 2 == 1 || q % 2 == 1), unit % 2 == 1 { unit += 1 }
                unit = max(unit, 2)
                return Target(width: clamp(p * unit), height: clamp(q * unit), rotation: rotation)
            }
            let tw = (area * aspect).squareRoot(), th = (area / aspect).squareRoot()
            return Target(width: clamp(even(tw)), height: clamp(even(th)), rotation: rotation)
        }

        private static func even(_ x: Double) -> Int {
            guard x.isFinite else { return 64 }
            return Int((min(max(x, 0), 100_000) / 2).rounded()) * 2
        }

        private static func clamp(_ x: Int) -> Int { min(max(x, 64), 4096) / 2 * 2 }
    }

    /// Where a camera's frames went in one stretch of time.
    struct Tally: Equatable {
        /// Handed to the recorder.
        var offered = 0
        /// Not the hardware decoder's (left out).
        var notHardware = 0
        /// Another player's for the same camera (left out).
        var otherPlayer = 0
        /// Over the frame rate (dropped).
        var gate = 0
        /// The encoder had as many as it may have waiting (dropped).
        var inFlight = 0
        /// The encoder dropped it.
        var encoder = 0
        /// Lost on the way (no encoder, a failed scale or encode, not decodable after a lost frame).
        var lost = 0
        /// Kept as video.
        var kept = 0

        mutating func add(_ o: Tally) {
            offered += o.offered
            notHardware += o.notHardware
            otherPlayer += o.otherPlayer
            gate += o.gate
            inFlight += o.inFlight
            encoder += o.encoder
            lost += o.lost
            kept += o.kept
        }
    }

    /// A Tally for each second (of the monotonic clock) of the last [seconds]: a fixed set, each used again for a
    /// later second.
    struct TallyBook {
        private var stamps: [Int]
        private var tallies: [Tally]

        init(seconds: Int) {
            let n = max(seconds, 1)
            stamps = Array(repeating: Int.min, count: n)
            tallies = Array(repeating: Tally(), count: n)
        }

        /// One more under [key], for time [t].
        mutating func count(_ key: WritableKeyPath<Tally, Int>, at t: Double) {
            guard t.isFinite, abs(t) < 1e12 else { return }
            let s = Int(t.rounded(.down))
            let n = stamps.count
            let i = ((s % n) + n) % n
            if stamps[i] != s {
                stamps[i] = s
                tallies[i] = Tally()
            }
            tallies[i][keyPath: key] += 1
        }

        /// What was counted from [from] to [to] (the whole seconds they touch), and how many seconds that is.
        func total(from: Double, to: Double) -> (tally: Tally, seconds: Int) {
            guard from.isFinite, to.isFinite, to >= from, abs(from) < 1e12, abs(to) < 1e12 else { return (Tally(), 0) }
            let a = Int(from.rounded(.down)), b = Int(to.rounded(.down))
            var sum = Tally()
            for i in stamps.indices where stamps[i] >= a && stamps[i] <= b { sum.add(tallies[i]) }
            return (sum, b - a + 1)
        }
    }

    /// The log's words for a clip.
    enum Report {
        /// "clip 1920×1080, 300 frames in 16.0 s (18.8 fps); stream offered 29.9 a second, dropped 0 gate / 0 in
        /// flight / 0 not hardware / 0 encoder / 0 other player / 2 lost; kept 18.7 a second; written at 30 fps"
        static func clip(width: Int, height: Int, frames: Int, seconds: Double, nominal: Double?, tally: Tally, over: Int) -> String {
            let rate = seconds > 0 ? Double(frames) / seconds : 0
            let at = nominal.map { "written at \(number($0)) fps" } ?? "written at the frames' own times"
            return "clip \(width)×\(height), \(frames) frames in \(String(format: "%.1f", seconds)) s (\(String(format: "%.1f", rate)) fps); "
                + stream(tally, over: over) + "; " + at
        }

        /// "no clip (1.4 s kept); stream offered …"
        static func none(kept: Double, tally: Tally, over: Int) -> String {
            "no clip (\(String(format: "%.1f", kept)) s kept); " + stream(tally, over: over)
        }

        static func stream(_ t: Tally, over: Int) -> String {
            let s = Double(max(over, 1))
            return "stream offered \(String(format: "%.1f", Double(t.offered) / s)) a second, dropped \(t.gate) gate / \(t.inFlight) in flight / "
                + "\(t.notHardware) not hardware / \(t.encoder) encoder / \(t.otherPlayer) other player / \(t.lost) lost; "
                + "kept \(String(format: "%.1f", Double(t.kept) / s)) a second"
        }

        private static func number(_ x: Double) -> String {
            x == x.rounded() ? String(Int(x)) : String(format: "%.2f", x)
        }
    }

    /// Choosing and timing a clip's frames.
    enum Cut {
        /// A clip's frames taken before its wait ([early]), then those that came after them ([late]).
        static func merge<S: CameraRecorderSample>(_ early: [S], _ late: [S]) -> [S] {
            guard let last = early.last else { return late }
            return early + late.filter { $0.seq > last.seq }
        }

        /// [samples] in unbroken runs: each from a keyframe, of one shape, with nothing missing between its frames
        /// and no pause longer than [maxGap] seconds (a reconnect) inside it.
        static func runs<S: CameraRecorderSample>(_ samples: [S], maxGap: Double = .infinity) -> [[S]] {
            var runs: [[S]] = []
            var current: [S] = []
            for s in samples {
                if let prev = current.last, s.seq == prev.seq + 1, s.shape == prev.shape, s.time - prev.time <= maxGap {
                    current.append(s)
                    continue
                }
                if !current.isEmpty { runs.append(current) }
                current = s.isKey ? [s] : []
            }
            if !current.isEmpty { runs.append(current) }
            return runs
        }

        /// How long the last of frames at [times] is shown: as long as the gap before it, within a 60th of a second
        /// and half a second (a 15th when it's the only one).
        static func lastLength(_ times: [Double]) -> Double {
            guard times.count >= 2 else { return 1.0 / 15 }
            let gap = times[times.count - 1] - times[times.count - 2]
            guard gap.isFinite else { return 1.0 / 15 }
            return min(max(gap, 1.0 / 60), 0.5)
        }

        /// How long [run] plays.
        static func seconds<S: CameraRecorderSample>(_ run: [S]) -> Double {
            guard let first = run.first, let last = run.last else { return 0 }
            return last.time - first.time + lastLength(run.suffix(2).map { $0.time })
        }

        /// The longest run in [samples] (the later of two as long), when it plays for at least [atLeast] seconds.
        static func pick<S: CameraRecorderSample>(_ samples: [S], atLeast: Double, maxGap: Double = .infinity) -> [S]? {
            var best: [S] = []
            var longest = 0.0
            for run in runs(samples, maxGap: maxGap) {
                let s = seconds(run)
                if s >= longest {
                    best = run
                    longest = s
                }
            }
            guard !best.isEmpty, longest >= atLeast else { return nil }
            return best
        }

        /// The frame rates a clip may be written at (each a whole number of 600ths of a second a frame).
        static let rates: [Double] = [10, 12, 15, 20, 24, 25, 30]

        /// The frame rate frames at [times] are written at: the lowest of `rates` at or over their own (about) that
        /// puts each at a slot of it near enough its own time (`slots`); nil when none does (each at its own time
        /// then). The track's frame rate is read from its frames' times, so on a rate's slots players show that rate.
        static func nominalRate(_ times: [Double], scale: Double) -> Double? {
            guard times.count >= 3, let first = times.first, let last = times.last, last > first, scale > 0 else { return nil }
            let measured = Double(times.count - 1) / (last - first)
            guard measured.isFinite else { return nil }
            for r in rates where r >= measured * 0.97 {
                let slot = scale / r
                guard slot == slot.rounded(), slots(times, fps: r) != nil else { continue }
                return r
            }
            return nil
        }

        /// Frames at [times] on slots of [fps] from the first: each at the slot nearest its own time, a later slot
        /// than the frame before; nil when any ends up further than 1.5 slots, or 60 ms, from its own time.
        static func slots(_ times: [Double], fps: Double) -> [Int64]? {
            guard let t0 = times.first, fps.isFinite, fps > 0 else { return nil }
            let limit = min(1.5 / fps, 0.06)
            var out: [Int64] = []
            out.reserveCapacity(times.count)
            for t in times {
                let d = (t - t0) * fps
                var k: Int64 = d.isFinite ? Int64(min(max(d, 0), 1e12).rounded()) : 0
                if let p = out.last, k <= p { k = p + 1 }
                let off = abs(Double(k) / fps - (t - t0))
                guard off.isFinite, off <= limit else { return nil }
                out.append(k)
            }
            return out
        }

        /// Each of frames at [times] (in order) as a start and a length in ticks of [scale] a second, from zero:
        /// starts always later than the one before, each lasting until the next, the last as `lastLength` says. On
        /// [fps]'s slots when they fit (`slots`, and a slot is a whole number of ticks), else at their own times.
        static func ticks(_ times: [Double], scale: Double, fps: Double? = nil) -> [(start: Int64, length: Int64)] {
            guard let t0 = times.first, scale.isFinite, scale > 0 else { return [] }
            if let fps, fps > 0, (scale / fps).rounded() == scale / fps, let k = slots(times, fps: fps) {
                let slot = Int64((scale / fps).rounded())
                let tail = slot * Int64(max(1, min(lastLength(times) * fps, 1e6).rounded()))
                var out: [(start: Int64, length: Int64)] = []
                out.reserveCapacity(k.count)
                for i in k.indices {
                    out.append((start: k[i] * slot, length: i + 1 < k.count ? (k[i + 1] - k[i]) * slot : tail))
                }
                return out
            }
            var starts: [Int64] = []
            starts.reserveCapacity(times.count)
            for t in times {
                let d = (t - t0) * scale
                var s: Int64 = d.isFinite ? Int64(min(max(d, 0), 1e15).rounded()) : 0
                if let p = starts.last, s <= p { s = p + 1 }
                starts.append(s)
            }
            let tail = Int64(max(1, min(lastLength(times) * scale, 1e15).rounded()))
            var out: [(start: Int64, length: Int64)] = []
            out.reserveCapacity(starts.count)
            for i in starts.indices {
                out.append((start: starts[i], length: i + 1 < starts.count ? starts[i + 1] - starts[i] : tail))
            }
            return out
        }
    }
}
// MARK: - End of the ring
#endif
