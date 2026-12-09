import AVFoundation
import CoreImage

/// A camera event's video made clear the way its picture is (`PictureTone`). The doorbell's view of the street through
/// the shaded porch plays milky, and a room at night dim and flat, while the alert's picture of the same moment had
/// been cleared: the picture looked right and its video didn't. The clip's file stays as it came (the Mac's recorder
/// writes the camera's frames as they are, and Google's clip is Google's): the curve goes on as it plays.
///
/// One curve for the whole clip, from three of its frames counted together (a quarter, half and three quarters of the
/// way through): it doesn't flicker, and one moment (headlights across the drive) doesn't decide it. A clip already
/// clear gets none and plays exactly as before.
enum ClipTone {
    /// The curve for [asset]'s video (256 values), or nil when it's clear as it is or its frames can't be read.
    static func curve(for asset: AVAsset) async -> [UInt8]? {
        guard let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0.3 else { return nil }
        let frames = AVAssetImageGenerator(asset: asset)
        frames.appliesPreferredTrackTransform = true
        frames.maximumSize = CGSize(width: 480, height: 480)
        // (Any frame near there will do.)
        frames.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        frames.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        var counts = [Int](repeating: 0, count: 256)
        var read = 0
        for share in [0.25, 0.5, 0.75] {
            let at = CMTime(seconds: duration.seconds * share, preferredTimescale: 600)
            guard let frame = try? await frames.image(at: at).image, let h = PictureTone.histogram(frame) else { continue }
            for v in 0..<256 { counts[v] += h[v] }
            read += 1
        }
        guard read > 0 else { return nil }
        return PictureTone.curve(counts)
    }

    /// What plays [asset] through its curve, or nil when it needs none (or none can be made: it plays as it came).
    static func composition(for asset: AVAsset) async -> AVVideoComposition? {
        guard let table = await curve(for: asset) else { return nil }
        return await composition(for: asset, curve: table)
    }

    static func composition(for asset: AVAsset, curve table: [UInt8]) async -> AVVideoComposition? {
        guard let data = curvesData(table), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return try? await AVVideoComposition.videoComposition(with: asset) { request in
            let source = request.sourceImage
            guard let filter = CIFilter(name: "CIColorCurves") else {
                request.finish(with: source, context: nil)
                return
            }
            filter.setValue(source, forKey: kCIInputImageKey)
            filter.setValue(data, forKey: "inputCurvesData")
            filter.setValue(CIVector(x: 0, y: 1), forKey: "inputCurvesDomain")
            // (The curve was worked out on the picture as it's seen, so it's applied to it that way.)
            filter.setValue(space, forKey: "inputColorSpace")
            request.finish(with: filter.outputImage?.cropped(to: source.extent) ?? source, context: nil)
        }
    }

    /// [table] as Core Image's colour curves take it: red, green and blue for each of its 256 steps (the same curve
    /// on each, so the colours stay as they were), as 32-bit numbers from 0 to 1.
    static func curvesData(_ table: [UInt8]) -> Data? {
        guard table.count == 256 else { return nil }
        var values = [Float32]()
        values.reserveCapacity(768)
        for v in table {
            let x = Float32(v) / 255
            values.append(x); values.append(x); values.append(x)
        }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
