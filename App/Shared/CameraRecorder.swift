#if os(macOS)
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os

/// Each camera's last twenty seconds as real video, on the Mac that sends the family's alerts
/// (`FrameGrabber.keepsMoments`), so an event's clip is the camera's own motion at its own frame rate (at most 15 a
/// second) from a few seconds before the event to the seconds after it. Until now the clip was a slideshow of the
/// pictures kept for alerts (`EventClip.write`), two and a half a second; that stays as the fallback when there's no
/// video here (the camera's frames came from the software decoder, the stream had just started, or nothing was kept).
///
/// `FrameGrabber.renderFrame` hands over each frame the hardware decoder made (`feed`, on WebRTC's thread: a lock and a
/// dispatch, nothing that waits). At most 15 a second go to the camera's own H.264 encoder (VideoToolbox, the Mac's
/// media engine), on the camera's own serial queue, with a keyframe at least every second; the encoded frames are kept,
/// compressed, from a keyframe at least twenty seconds back. A new encoder is made when the picture's size changes (a
/// stream starts small and grows). `clip` writes an event's stretch of them to an MP4 as they are (no new encode).
///
/// Limits, so nothing grows without bound:
/// - Memory: about 3 Mbit/s for 1080p (4 at most), so about 8 MB per camera for its 20 s and the keyframe before;
///   never more than 16 MB or 450 frames per camera, nor more than 12 cameras (192 MB at the very worst; about 50 MB
///   for the family's six). At most 3 decoded frames per camera wait for its encoder; more are dropped, not queued.
///   A clip being made holds its own frames (the same buffers, not copies) until it's written.
/// - CPU: the encoding is the media engine's. On WebRTC's thread, per frame: two locks and, at most 15 times a second,
///   a dispatch. Per encoded frame: a few reads of the sample and an append; once a second, the oldest second goes.
///   Where a hardware encoder can't be had, VideoToolbox's software one is used (logged), a fraction of a core each.
/// - A camera whose frames stop has its encoder let go after 10 s and everything else after 45 s; all of it goes
///   within a couple of seconds of `keepsMoments` going false.
enum CameraRecorder {
    /// Frames a second, at most.
    static let fps: Double = 15
    /// A keyframe at least this often (the encoder's own setting; one is asked for if it's late by a fifth more).
    static let keyEvery: Double = 1
    /// How far back the video goes (from a keyframe at or before then).
    static let span: Double = 20
    /// The most kept per camera, whatever the span.
    static let maxBytes = 16_000_000
    static let maxFrames = 450
    /// The most cameras recorded at once.
    static let maxCameras = 12
    /// The fewest seconds worth a clip: under that, the slideshow.
    static let fewestSeconds: Double = 2
    /// Decoded frames handed to a camera's encoder and not yet back, at most.
    fileprivate static let maxInFlight = 3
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
    /// The clip's clock (90 kHz, video's usual).
    fileprivate static let timescale: CMTimeScale = 90_000
    /// How long after the clip's end it waits for the encoder's last frames.
    fileprivate static let settle: Double = 1
    /// The longest it waits for a clip's end to come, and the longest clip.
    fileprivate static let maxWait: Double = 30
    fileprivate static let maxWindow: Double = 60

    fileprivate static let log = Logger(subsystem: "com.woodruff.family", category: "camera")

    // MARK: Fed by the stream

    /// One decoded frame of [camera]'s stream, from [source] (its `FrameGrabber`), on WebRTC's thread. Never waits:
    /// a frame the encoder has no room for is dropped.
    static func feed(_ pixels: CVPixelBuffer, rotation: Int, camera: String, source: AnyObject) {
        guard FrameGrabber.keepsMoments, !camera.isEmpty, let recorder = recorder(for: camera, create: true) else { return }
        recorder.take(pixels, rotation: rotation, at: Clock.now(), wall: Date(), from: ObjectIdentifier(source))
    }

    // MARK: An event's clip

    /// [camera]'s video from the last keyframe at or before [from] to [to], as an MP4 at [file], and how long it is.
    /// It waits until [to] has passed (and a second more, for the encoder's last frames). The frames from before the
    /// wait are taken first, so none of them can age out while it waits. nil (and nothing at [file]) when there's no
    /// video of it: the camera isn't recorded here, or under `fewestSeconds` of it was kept; the slideshow then.
    static func clip(camera: String, from: Date, to: Date, file: URL) async -> (url: URL, seconds: Double)? {
        let length = to.timeIntervalSince(from)
        guard length > 0, length <= maxWindow, let recorder = recorder(for: camera, create: false) else { return nil }
        let early = recorder.frames(from: from, to: to)
        let wait = to.timeIntervalSinceNow + settle
        if wait.isFinite, wait > 0 { try? await Task.sleep(nanoseconds: UInt64(min(wait, maxWait) * 1_000_000_000)) }
        let late = recorder.frames(from: from, to: to)
        let all = Cut.merge(early, late)
        guard let run = Cut.pick(all, atLeast: fewestSeconds) else {
            let kept = Cut.runs(all).map { Cut.seconds($0) }.max() ?? 0
            let left = String(format: "%.1f", kept), name = short(camera)
            CameraRecorder.log.notice("camera video for \(name, privacy: .public): \(left, privacy: .public) s kept, too little for a clip")
            return nil
        }
        guard let seconds = await write(run, to: file) else { return nil }
        return (file, seconds)
    }

    /// [run] (one shape, from a keyframe, in decode order) as an MP4 at [file], as it was encoded: its length in
    /// seconds, or nil (and no file) when it couldn't be written.
    private static func write(_ run: [RecordedFrame], to file: URL) async -> Double? {
        guard let first = run.first, let last = run.last else { return nil }
        let ticks = Cut.ticks(run.map { $0.time }, scale: Double(timescale))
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
        return length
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
    }

    /// The average bit rate for a [width] by [height] picture: about 3 Mbit/s for 1080p, 1.4 for 720p.
    fileprivate static func bitRate(width: Int, height: Int) -> Int {
        Int(min(max(Double(width) * Double(height) * 1.5, 500_000), 4_000_000))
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
    var seq: Int
}

/// One camera's encoder and its kept video. `take` is called on WebRTC's thread, the encoder is driven on [queue],
/// and the encoder hands frames back on a thread of its own; [lock] guards what they share. It's never held while
/// calling into VideoToolbox (whose handler may be called before the call returns, and takes it).
fileprivate final class Recorder: @unchecked Sendable {
    let camera: String
    private let queue: DispatchQueue

    // Shared (with [lock] held).
    private let lock = NSLock()
    private var ring = CameraRecorder.Ring<RecordedFrame>(span: CameraRecorder.span, maxBytes: CameraRecorder.maxBytes,
                                                          maxCount: CameraRecorder.maxFrames)
    private var gate = CameraRecorder.Gate(fps: CameraRecorder.fps)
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
    private var width = 0
    private var height = 0
    private var rotation = 0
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

    /// On WebRTC's thread: the frame goes to the encoder if it's due (at most 15 a second) and there's room.
    func take(_ pixels: CVPixelBuffer, rotation: Int, at now: Double, wall: Date, from source: ObjectIdentifier) {
        lock.lock()
        guard !retired else { lock.unlock(); return }
        // One stream per camera: another player's frames for it (one taking over from another) wait until the first's stop.
        if let owner, owner != source, now - lastFrameAt < CameraRecorder.handOver { lock.unlock(); return }
        owner = source
        lastFrameAt = now
        let due = queued + pending < CameraRecorder.maxInFlight && gate.admit(now)
        if due { queued += 1 }
        lock.unlock()
        guard due else { return }
        queue.async { [weak self] in self?.encode(pixels, rotation: rotation, at: now, wall: wall) }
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
            return
        }
        // Each frame's time must be later than the one before (the encoder's rule).
        guard time > lastTime else { return }
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        guard w >= 64, h >= 64, w <= 4096, h <= 4096 else { return }
        if session == nil || w != width || h != height || rotation != self.rotation {
            endSession()
            guard time >= nextTry else { return }
            guard let made = Self.makeSession(width: w, height: h) else {
                let delay = backOff(at: time)
                CameraRecorder.log.notice("camera video for \(CameraRecorder.short(self.camera), privacy: .public): no H.264 encoder for \(w, privacy: .public)x\(h, privacy: .public), trying again in \(delay, privacy: .public) s")
                return
            }
            session = made.session
            width = w
            height = h
            self.rotation = rotation
            askedKeyAt = -Double.infinity
            failures = 0
            lock.lock()
            generation += 1
            shape += 1
            pending = 0
            lastFormat = nil
            lastOutputAt = time
            lock.unlock()
            let rate = String(format: "%.1f", Double(CameraRecorder.bitRate(width: w, height: h)) / 1_000_000)
            CameraRecorder.log.notice("camera video for \(CameraRecorder.short(self.camera), privacy: .public): recording \(w, privacy: .public)x\(h, privacy: .public) at \(rate, privacy: .public) Mbit/s (\(made.hardware ? "hardware" : "software", privacy: .public) encoder)")
        }
        guard let session else { return }
        lastTime = time
        // A keyframe is asked for when the encoder's own is late.
        var properties: CFDictionary?
        if time - max(askedKeyAt, keyAt) >= CameraRecorder.keyEvery * 1.2 {
            askedKeyAt = time
            properties = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
        }
        lock.lock()
        pending += 1
        let gen = generation
        lock.unlock()
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels,
                                                     presentationTimeStamp: CMTime(seconds: time, preferredTimescale: CameraRecorder.timescale),
                                                     duration: .invalid, frameProperties: properties, infoFlagsOut: nil,
                                                     outputHandler: { [weak self] result, flags, sample in
            self?.encoded(result, flags, sample, generation: gen, wall: wall, rotation: rotation)
        })
        guard status != noErr else { failures = 0; return }
        lock.lock()
        if gen == generation { pending = max(0, pending - 1) }
        lock.unlock()
        failures += 1
        if status == kVTInvalidSessionErr || failures >= 5 {
            endSession()
            let delay = backOff(at: time)
            CameraRecorder.log.notice("camera video for \(CameraRecorder.short(self.camera), privacy: .public): the encoder failed (\(Int(status), privacy: .public)), starting it again in \(delay, privacy: .public) s")
        }
    }

    /// On [queue]: no new encoder until a while from [time] (longer each time in a row); how long, in seconds.
    private func backOff(at time: Double) -> Int {
        let delay = retryDelay
        nextTry = time + delay
        retryDelay = min(delay * 2, CameraRecorder.retryAtMost)
        return Int(delay)
    }

    /// On the encoder's thread (or [queue], before the encode call returns): a frame back from the encoder, kept.
    private func encoded(_ status: OSStatus, _ flags: VTEncodeInfoFlags, _ sample: CMSampleBuffer?, generation gen: Int, wall: Date, rotation: Int) {
        let now = CameraRecorder.Clock.now()
        // What's needed of it, read before the lock is taken.
        var frame: RecordedFrame?
        if status == noErr, let sample, CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) == 1,
           let format = CMSampleBufferGetFormatDescription(sample),
           CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video, CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264 {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if pts.isValid, pts.isNumeric, pts.seconds.isFinite {
                frame = RecordedFrame(buffer: sample, format: format, time: pts.seconds, wall: wall, isKey: CameraRecorder.isKey(sample),
                                      bytes: max(0, CMSampleBufferGetTotalSampleSize(sample)), shape: 0, rotation: rotation, seq: 0)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !retired else { return }
        pending = max(0, pending - 1)
        lastOutputAt = now
        outputErrors = status == noErr ? 0 : outputErrors + 1
        guard var frame else {
            // A frame lost (not one the encoder chose to drop, which nothing after it needs): nothing more is kept
            // until the next keyframe, since what follows may need it.
            if !flags.contains(.frameDropped) { ring.breakChain() }
            return
        }
        if let last = lastFormat, !(last === frame.format || CMFormatDescriptionEqual(last, otherFormatDescription: frame.format)) { shape += 1 }
        lastFormat = frame.format
        frame.shape = shape
        if frame.isKey { lastKeyAt = frame.time }
        if ring.append(frame, now: now) { delivered = true }
    }

    /// On [queue]: the encoder goes (what it still hands back is left out).
    private func endSession() {
        lock.lock()
        generation += 1
        pending = 0
        outputErrors = 0
        lock.unlock()
        guard let s = session else { return }
        session = nil
        width = 0
        height = 0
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
        // At most twice the average in any one second (bytes, then seconds).
        _ = put(kVTCompressionPropertyKey_DataRateLimits, [NSNumber(value: rate / 4), NSNumber(value: 1)] as CFArray)
        _ = VTCompressionSessionPrepareToEncodeFrames(session)
        return true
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

    /// At most [fps] frames a second of a stream's, evenly: frames on a grid one interval apart, each let through
    /// up to a quarter interval early, the grid starting again (at the frame, less that quarter) when it has fallen
    /// more than an interval behind, after a pause or a slower stretch, so there's no burst to catch up. A stream at
    /// or under [fps] keeps every frame, even with its frames a quarter interval early or late; a faster one keeps
    /// [fps] a second on average (16 in a second at the most).
    struct Gate {
        let interval: Double
        let slack: Double
        private var due: Double?

        init(fps: Double) {
            interval = 1 / max(fps, 1)
            slack = interval / 4
            due = nil
        }

        mutating func admit(_ t: Double) -> Bool {
            guard t.isFinite else { return false }
            if let due, t < due - slack { return false }
            var base = due ?? t
            if base < t - interval { base = t - slack }
            due = base + interval
            return true
        }
    }

    /// Choosing and timing a clip's frames.
    enum Cut {
        /// A clip's frames taken before its wait ([early]), then those that came after them ([late]).
        static func merge<S: CameraRecorderSample>(_ early: [S], _ late: [S]) -> [S] {
            guard let last = early.last else { return late }
            return early + late.filter { $0.seq > last.seq }
        }

        /// [samples] in unbroken runs: each from a keyframe, of one shape, with nothing missing between its frames.
        static func runs<S: CameraRecorderSample>(_ samples: [S]) -> [[S]] {
            var runs: [[S]] = []
            var current: [S] = []
            for s in samples {
                if let prev = current.last, s.seq == prev.seq + 1, s.shape == prev.shape {
                    current.append(s)
                    continue
                }
                if !current.isEmpty { runs.append(current) }
                current = s.isKey ? [s] : []
            }
            if !current.isEmpty { runs.append(current) }
            return runs
        }

        /// How long the last of frames at [times] is shown: as long as the gap before it, within a 30th of a second
        /// and half a second (a 15th when it's the only one).
        static func lastLength(_ times: [Double]) -> Double {
            guard times.count >= 2 else { return 1.0 / 15 }
            let gap = times[times.count - 1] - times[times.count - 2]
            guard gap.isFinite else { return 1.0 / 15 }
            return min(max(gap, 1.0 / 30), 0.5)
        }

        /// How long [run] plays.
        static func seconds<S: CameraRecorderSample>(_ run: [S]) -> Double {
            guard let first = run.first, let last = run.last else { return 0 }
            return last.time - first.time + lastLength(run.suffix(2).map { $0.time })
        }

        /// The longest run in [samples] (the later of two as long), when it plays for at least [atLeast] seconds.
        static func pick<S: CameraRecorderSample>(_ samples: [S], atLeast: Double) -> [S]? {
            var best: [S] = []
            var longest = 0.0
            for run in runs(samples) {
                let s = seconds(run)
                if s >= longest {
                    best = run
                    longest = s
                }
            }
            guard !best.isEmpty, longest >= atLeast else { return nil }
            return best
        }

        /// Each of frames at [times] (in order) as a start and a length in ticks of [scale] a second, from zero:
        /// starts always later than the one before, each lasting until the next, the last as `lastLength` says.
        static func ticks(_ times: [Double], scale: Double) -> [(start: Int64, length: Int64)] {
            guard let t0 = times.first, scale.isFinite, scale > 0 else { return [] }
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
