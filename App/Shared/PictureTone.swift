import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A camera alert's picture made clear when it comes out washed out or dark. The doorbell sees the street through a
/// shaded porch, and its view of a car out there came out milky (its darkest parts a light grey, 89 of 255: a fog over
/// the alert); a room at night comes from the camera's night vision dim and flat. Google Home's own alert pictures are
/// toned so they're clear, and the family's were sent as they came.
///
/// One tone curve for the picture, from how bright its parts are: its darkest and lightest parts (leaving out the
/// odd speck) are spread over nearly the whole range, by at most a little over twice (more brings up only grain), and
/// a picture still dark after that has its middle tones lifted. The same curve goes on red, green and blue, so the
/// colours stay as they were. A picture already clear is left exactly as it is.
enum PictureTone {
    /// Where the darkest and lightest parts go.
    static let black = 4, white = 250
    /// A picture whose darkest parts are at most this and lightest at least `clearWhite` has its range already.
    static let clearBlack = 32, clearWhite = 200
    /// The most the range is spread.
    static let mostGain = 2.3
    /// The picture's body: all of it but its darkest and its lightest `bodyShare`. A milky picture with one dark thing
    /// in it and one bright one (a room under night vision, grey all over, with a ceiling fan near black and the
    /// camera's own lettering white) has the whole range already by those few parts, and was left as it came. When
    /// the body's darkest part is lighter than `bodyBlack`, the body is spread instead, and what lies outside it is
    /// pressed together (to `tailSlope` of its range), never cut off. (On the family's kept pictures of a week, that
    /// was a room at night; every picture the rule leaves alone had a body starting under 60.)
    static let bodyShare = 0.03
    static let bodyBlack = 60
    static let tailSlope = 0.35
    /// The middle tones are lifted when the picture's middle is still darker than this, towards `lifted`, by at most
    /// `mostLift` (black stays black: a gamma lifted it into a grey).
    static let dark = 70, lifted = 116
    static let mostLift = 0.8
    /// Who or what the picture is cut close on, standing in shade with daylight behind (somebody on the porch, seen
    /// by the doorbell against the street: a dark shape, nothing of them to make out). When the subject's middle is
    /// darker than `shade` and at least `shadeGap` darker than the picture's, the dark tones are lifted until it
    /// reaches `shadeTo`, by at most `mostShadeLift`. Black stays black and the bright parts hardly move (the lift is
    /// `x(1-x)³`: most of it a quarter of the way up).
    /// Only a subject dark all through (nine tenths of it under `shadeTop`) in a picture that is bright round them
    /// (its own middle at `shadeTop` or brighter: the daylight behind). The subject is counted in the middle of its
    /// rectangle, which on somebody standing is coat and legs: dark clothes in the sun are as dark there as shade,
    /// and a clear picture of them was lifted, lighter and flatter. On a drive or a lawn the picture round them
    /// isn't that bright, and it stays as it came; so does one where their head, looked at by itself (`litFace`), is
    /// lit. Both only ever hold the lift back. Somebody in dark clothes on pale ground whose face doesn't show (seen
    /// from behind, or under a hood) is still taken for somebody in shade.
    static let shade = 80, shadeGap = 30, shadeTo = 104, shadeTop = 125
    static let mostShadeLift = 1.7

    /// The curve every red, green and blue value goes through, for a picture whose brightness values (0 to 255) are
    /// counted in [histogram] (256 counts); nil when the picture is clear as it is (the curve would hardly move it).
    static func curve(_ histogram: [Int]) -> [UInt8]? {
        guard histogram.count == 256 else { return nil }
        let total = histogram.reduce(0, +)
        guard total >= 64 else { return nil }
        /// The brightness below which [share] of the picture is.
        func value(_ share: Double) -> Int {
            let target = Double(total) * share
            var sum = 0
            for (v, n) in histogram.enumerated() {
                sum += n
                if Double(sum) >= target { return v }
            }
            return 255
        }
        let lo = value(0.005), hi = value(0.995), mid = value(0.5)
        let middle = min(max(Double(mid) / 255, 0), 1)
        let floor = Double(black), ceiling = Double(white)
        // Its range spread over nearly all there is, unless it has that already.
        var linear: (Double) -> Double = { min(max($0, 0), 255) }
        if lo > clearBlack || hi < clearWhite {
            let spread = Double(max(hi - lo, 1))
            let room = ceiling - floor
            let gain = min(room / spread, mostGain)
            // With the spread held back, the range lands where the picture's own middle says: a dark one stays dark at
            // the bottom (night stays night), a bright one stays bright at the top.
            let slack = max(0, room - spread * gain)
            let offset = floor + slack * middle
            let from = Double(lo)
            linear = { min(max(($0 - from) * gain + offset, 0), 255) }
        } else {
            // It has the whole range, but perhaps only by a few dark and a few bright parts: its body is looked at.
            let bodyLo = value(bodyShare), bodyHi = value(1 - bodyShare)
            if bodyLo > bodyBlack, bodyHi > bodyLo {
                let l = Double(lo), h = Double(hi), bl = Double(bodyLo), bh = Double(bodyHi)
                // Where the body's darkest and lightest parts go, leaving the parts outside it a third of their range.
                let toe = floor + (bl - l) * tailSlope
                let shoulder = ceiling - (h - bh) * tailSlope
                let spread = bh - bl
                var gain = (shoulder - toe) / spread
                var start = toe
                if gain > mostGain {
                    start = toe + ((shoulder - toe) - spread * mostGain) * middle
                    gain = mostGain
                }
                let end = start + spread * gain
                let bodyGain = gain, bodyStart = start
                linear = { v in
                    let x: Double
                    if v <= bl {
                        x = floor + (v - l) * (bodyStart - floor) / max(bl - l, 1)
                    } else if v >= bh {
                        x = end + (v - bh) * (ceiling - end) / max(h - bh, 1)
                    } else {
                        x = bodyStart + (v - bl) * bodyGain
                    }
                    return min(max(x, 0), 255)
                }
            }
        }
        // Still dark in the middle (a room at night): the middle tones lifted, the ends where they are.
        var lift = 0.0
        let m = linear(Double(mid)) / 255
        if m * 255 < Double(dark), m > 0.004 {
            lift = min(mostLift, max(0, (Double(lifted) / 255 - m) / (m * (1 - m))))
        }
        var table = [UInt8](repeating: 0, count: 256)
        var moved = 0.0
        for v in 0...255 {
            let x = linear(Double(v)) / 255
            let o = min(max((255 * (x + lift * x * (1 - x))).rounded(), 0), 255)
            table[v] = UInt8(o)
            // How far the parts that are in the picture move (not the values it doesn't have).
            if v >= lo, v <= hi { moved = max(moved, abs(o - Double(v))) }
        }
        return moved < 8 ? nil : table
    }

    /// The brightness below which [share] (half, unless said) of what [histogram] counts is, once through [table]
    /// (nil: as it is).
    static func middle(_ histogram: [Int], through table: [UInt8]?, share: Double = 0.5) -> Int? {
        guard histogram.count == 256 else { return nil }
        let total = histogram.reduce(0, +)
        guard total >= 64 else { return nil }
        let target = Double(total) * share
        var sum = 0
        for (v, n) in histogram.enumerated() {
            sum += n
            if Double(sum) >= target { return table.map { Int($0[v]) } ?? v }
        }
        return nil
    }

    /// [table] (the picture's own curve; nil: none, the picture as it is) with the dark tones lifted, for a picture
    /// cut close on a subject in shade: [subject] counts the subject's brightness values, [picture] the whole cut's.
    /// nil when the subject isn't in shade with daylight behind (the picture keeps [table]).
    static func shadeCurve(after table: [UInt8]?, subject: [Int], picture: [Int]) -> [UInt8]? {
        guard table == nil || table?.count == 256,
              let s = middle(subject, through: table), let p = middle(picture, through: table),
              let top = middle(subject, through: table, share: 0.9),
              s < shade, p - s >= shadeGap, p >= shadeTop, s > 2, top < shadeTop else { return nil }
        let m = Double(s) / 255
        let lift = min(mostShadeLift, (Double(shadeTo) / 255 - m) / (m * (1 - m) * (1 - m) * (1 - m)))
        guard lift > 0.15 else { return nil }
        return (0...255).map { v -> UInt8 in
            let x = Double(table.map { Int($0[v]) } ?? v) / 255
            let k = 1 - x
            return UInt8(min(max((255 * (x + lift * x * k * k * k)).rounded(), 0), 255))
        }
    }

    /// Whether the subject's head is lit: [head] counts the brightness values of the head by itself (`headPatch`),
    /// and its middle, once through [table] (the picture's own curve; nil: as it is), is at `shadeTop` or brighter.
    /// Somebody in the sun in dark clothes, not in shade. It takes a face turned to the camera in a rectangle drawn
    /// close round them: half the patch has to be lit. (A head too small to count says nothing: false.)
    static func litFace(_ head: [Int], through table: [UInt8]?) -> Bool {
        guard table == nil || table?.count == 256, let m = middle(head, through: table) else { return false }
        return m >= shadeTop
    }

    /// How much of the band's own curve each of [height] rows takes, the band being rows [top] up to [bottom]: all of
    /// it inside, none of it far outside, and between the two over [ramp] rows on either side (no edge to see where
    /// the one tone meets the other).
    static func bandWeights(height: Int, top: Int, bottom: Int, ramp: Int) -> [Double] {
        guard height > 0 else { return [] }
        let r = Double(max(1, ramp))
        return (0..<height).map { y -> Double in
            if y >= top && y < bottom { return 1 }
            let d = y < top ? top - y : y - (bottom - 1)
            return max(0, 1 - Double(d) / r)
        }
    }

    #if canImport(CoreGraphics)
    /// How bright [image] is: its brightness values counted (256 counts) on about 200,000 of its pixels, evenly
    /// spread; nil when it can't be read. (A frame of an event's video, for the clip's curve: `ClipTone`.)
    static func histogram(_ image: CGImage) -> [Int]? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, w * h <= 16_000_000,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let rowBytes = ctx.bytesPerRow
        let px = data.bindMemory(to: UInt8.self, capacity: rowBytes * h)
        let step = max(1, Int((Double(w * h) / 200_000).squareRoot()))
        var counts = [Int](repeating: 0, count: 256)
        var y = 0
        while y < h {
            let row = px + y * rowBytes
            var x = 0
            while x < w {
                let p = row + x * 4
                counts[(Int(p[0]) * 77 + Int(p[1]) * 150 + Int(p[2]) * 29) >> 8] += 1
                x += step
            }
            y += step
        }
        return counts
    }

    /// Where the head of the person in [subject] is (their rectangle, head to foot): its top eighth, the middle third
    /// across.
    static func headPatch(of subject: CGRect) -> CGRect {
        CGRect(x: subject.minX + subject.width / 3, y: subject.minY, width: subject.width / 3, height: subject.height / 8)
    }

    /// [image] made clear (`curve`), or nil when it's clear as it is (or couldn't be read). [band]: the rows that will
    /// be seen (shares of the picture's height, from its top), when it's shown cut to a wide tile: the widgets show
    /// the middle of a square doorbell picture, the street through the porch, and that band is made clear by its own
    /// curve; the rest by the whole picture's (the doorbell's lock screen widget shows nearly all of it).
    /// [subject]: where the person the picture is cut close on is in it (a unit rectangle from its top left, round
    /// them head to foot), for somebody in shade (`shadeCurve`; with a lit face they aren't, `litFace`).
    static func clarified(_ image: CGImage, band: (top: Double, bottom: Double)? = nil, subject: CGRect? = nil) -> CGImage? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, w * h <= 16_000_000,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let rowBytes = ctx.bytesPerRow
        let px = data.bindMemory(to: UInt8.self, capacity: rowBytes * h)
        /// How bright the rows [from] up to [to] are (their columns [left] up to [right]; all of them unless said),
        /// counted on about 200,000 of their pixels, evenly spread.
        func histogram(_ from: Int, _ to: Int, _ left: Int = 0, _ right: Int = .max) -> [Int] {
            let right = min(right, w)
            let step = max(1, Int((Double(max(1, right - left) * max(1, to - from)) / 200_000).squareRoot()))
            var counts = [Int](repeating: 0, count: 256)
            var y = from
            while y < to {
                let row = px + y * rowBytes
                var x = left
                while x < right {
                    let p = row + x * 4
                    counts[(Int(p[0]) * 77 + Int(p[1]) * 150 + Int(p[2]) * 29) >> 8] += 1
                    x += step
                }
                y += step
            }
            return counts
        }
        let all = histogram(0, h)
        var whole = curve(all)
        // Cut close on somebody in shade: the dark tones lifted too. The subject is counted in the middle of its own
        // rectangle (its edges are what's behind it), and its head by itself first: a lit face isn't in shade.
        if let subject, band == nil {
            /// How bright the part of the picture in [r] is (a unit rectangle, kept inside the picture).
            func counted(_ r: CGRect) -> [Int] {
                let left = min(max(0, Int(r.minX * Double(w))), w - 1), right = min(w, max(left + 1, Int(r.maxX * Double(w))))
                let top = min(max(0, Int(r.minY * Double(h))), h - 1), bottom = min(h, max(top + 1, Int(r.maxY * Double(h))))
                return histogram(top, bottom, left, right)
            }
            if !litFace(counted(headPatch(of: subject)), through: whole),
               let lifted = shadeCurve(after: whole, subject: counted(subject.insetBy(dx: subject.width * 0.2, dy: subject.height * 0.12)),
                                       picture: all) {
                whole = lifted
            }
        }
        var rows: (top: Int, bottom: Int)?
        var inBand: [UInt8]?
        if let band {
            let top = min(max(0, Int((band.top * Double(h)).rounded(.down))), h - 1)
            let bottom = min(h, max(top + 1, Int((band.bottom * Double(h)).rounded(.up))))
            if top > 0 || bottom < h {
                rows = (top, bottom)
                inBand = curve(histogram(top, bottom))
            }
        }
        guard whole != nil || inBand != nil else { return nil }
        let outside = whole ?? (0...255).map { UInt8($0) }
        let inside = inBand ?? outside
        let weights = rows.map { bandWeights(height: h, top: $0.top, bottom: $0.bottom, ramp: max(1, h / 8)) }
        var blended = [UInt8](repeating: 0, count: 256)
        for y in 0..<h {
            let k = weights?[y] ?? 0
            let table: [UInt8]
            if k >= 1 { table = inside } else if k <= 0 { table = outside } else {
                for v in 0...255 { blended[v] = UInt8((Double(inside[v]) * k + Double(outside[v]) * (1 - k)).rounded()) }
                table = blended
            }
            table.withUnsafeBufferPointer { t in
                let row = px + y * rowBytes
                for x in 0..<w {
                    let p = row + x * 4
                    p[0] = t[Int(p[0])]
                    p[1] = t[Int(p[1])]
                    p[2] = t[Int(p[2])]
                }
            }
        }
        return ctx.makeImage()
    }

    /// The rows of a [width] by [height] picture a wide tile (twice as wide as it is high) shows, filled and cut to
    /// it: its middle band; nil for a picture already about that wide (all of it shows).
    static func wideBand(width: Int, height: Int) -> (top: Double, bottom: Double)? {
        guard width > 0, height > 0 else { return nil }
        let shown = min(1, Double(width) / 2 / Double(height))
        guard shown < 0.95 else { return nil }
        return ((1 - shown) / 2, (1 + shown) / 2)
    }
    #endif
}
