import XCTest
import CoreGraphics

/// The numbers that decide how sharp a camera alert's picture is, on the apps' own file (App/Shared/SubjectCrop.swift,
/// linked into this folder): how much of the picture the close-up takes, how far it's widened before it's cut, and
/// the window the Apple TV's card shows. A close-up cut too tight is enlarged into a fog, on the alert and when it's
/// tapped: these hold it wide enough.
final class AlertPictureTests: XCTestCase {
    private let hd = CGSize(width: 1920, height: 1080)

    /// [r] lies in a picture [w] by [h] (to within rounding at its far edges).
    private func inside(_ r: CGRect, _ w: CGFloat, _ h: CGFloat) -> Bool {
        r.minX >= -0.001 && r.minY >= -0.001 && r.maxX <= w + 0.001 && r.maxY <= h + 0.001
    }

    func testATitleNamesWhatToFrame() {
        XCTAssertEqual(SubjectCrop.kind("Person seen"), .person)
        XCTAssertEqual(SubjectCrop.kind("Someone’s at the door"), .person)
        XCTAssertEqual(SubjectCrop.kind("Doorbell rang"), .person)
        XCTAssertEqual(SubjectCrop.kind("Animal seen"), .animal)
        XCTAssertEqual(SubjectCrop.kind("Vehicle seen"), .other)
        // Motion is the whole picture, never a close-up (as Google Home shows it).
        XCTAssertEqual(SubjectCrop.kind("Motion seen"), .whole)
    }

    func testAFarOffFigureGetsAGoodQuarterOfThePicturesHeight() throws {
        // Somebody across the yard: 40 by 90 pixels of a 1080p frame.
        let box = CGRect(x: 1000, y: 500, width: 40, height: 90)
        let f = try XCTUnwrap(SubjectCrop.frame(box, in: hd))
        XCTAssertEqual(f.width, 302.4, accuracy: 0.01)
        XCTAssertEqual(f.height, 302.4, accuracy: 0.01)
        XCTAssertTrue(f.contains(box))
        XCTAssertTrue(inside(f, 1920, 1080))
    }

    func testASmallStreamsCloseUpIsNeverUnder260Pixels() throws {
        let f = try XCTUnwrap(SubjectCrop.frame(CGRect(x: 300, y: 150, width: 20, height: 40), in: CGSize(width: 640, height: 360)))
        XCTAssertGreaterThanOrEqual(f.width, 260)
        XCTAssertGreaterThanOrEqual(f.height, 260)
        XCTAssertTrue(inside(f, 640, 360))
    }

    func testAWideSubjectIsFramedFourByThree() throws {
        let f = try XCTUnwrap(SubjectCrop.frame(CGRect(x: 700, y: 500, width: 400, height: 100), in: hd))
        XCTAssertEqual(f.width, 600, accuracy: 0.01)
        XCTAssertEqual(f.width / f.height, 4.0 / 3.0, accuracy: 0.001)
    }

    func testASubjectAtTheEdgeStaysInsideThePicture() throws {
        for box in [CGRect(x: 1895, y: 10, width: 20, height: 40), CGRect(x: 2, y: 1030, width: 30, height: 45)] {
            let f = try XCTUnwrap(SubjectCrop.frame(box, in: hd))
            XCTAssertTrue(inside(f, 1920, 1080), "\(f)")
        }
    }

    func testASubjectThatFillsThePictureIsNotCropped() {
        XCTAssertNil(SubjectCrop.frame(CGRect(x: 60, y: 40, width: 1800, height: 1000), in: hd))
        XCTAssertNil(SubjectCrop.frame(CGRect(x: 0, y: 0, width: 0, height: 10), in: hd))
        XCTAssertNil(SubjectCrop.frame(CGRect(x: 0, y: 0, width: 10, height: 10), in: .zero))
    }

    func testTheUnitFramingIsTheSameFramingInShares() throws {
        let unit = try XCTUnwrap(SubjectCrop.unitFocus(around: CGRect(x: 1000.0 / 1920, y: 500.0 / 1080, width: 40.0 / 1920, height: 90.0 / 1080),
                                                       width: 1920, height: 1080))
        XCTAssertEqual(unit.width * 1920, 302.4, accuracy: 0.01)
        XCTAssertEqual(unit.height * 1080, 302.4, accuracy: 0.01)
    }

    // MARK: The close-up, widened before it's cut

    func testATightFramingIsWidenedToOverAThirdOfThePicture() {
        // The 302-pixel square above, enlarged more than twice on an alert, was soft: it's cut 389 across instead.
        let tight = CGRect(x: 868.8 / 1920, y: 389.3 / 1080, width: 302.4 / 1920, height: 302.4 / 1080)
        let wide = SubjectCrop.widened(tight, width: 1920, height: 1080)
        XCTAssertEqual(wide.width * 1920, 388.8, accuracy: 0.01)
        XCTAssertEqual(wide.height * 1080, 388.8, accuracy: 0.01)
        // About the same middle.
        XCTAssertEqual(wide.midX, tight.midX, accuracy: 0.0001)
        XCTAssertEqual(wide.midY, tight.midY, accuracy: 0.0001)
    }

    func testAFramingAlreadyWideIsLeftAsItIs() {
        let wide = CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.6)
        XCTAssertEqual(SubjectCrop.widened(wide, width: 1920, height: 1080), wide)
        XCTAssertEqual(SubjectCrop.widened(wide, width: 0, height: 0), wide)
    }

    func testWidenedInACornerStaysInsideThePicture() {
        for tight in [CGRect(x: 0, y: 0, width: 0.1, height: 0.2), CGRect(x: 0.9, y: 0.8, width: 0.1, height: 0.2)] {
            let wide = SubjectCrop.widened(tight, width: 1920, height: 1080)
            XCTAssertGreaterThanOrEqual(wide.minX, 0)
            XCTAssertGreaterThanOrEqual(wide.minY, 0)
            XCTAssertLessThanOrEqual(wide.maxX, 1.000001)
            XCTAssertLessThanOrEqual(wide.maxY, 1.000001)
            XCTAssertGreaterThanOrEqual(min(wide.width * 1920, wide.height * 1080), 388.8 - 0.01)
        }
    }

    // MARK: The Apple TV's card

    func testTheCardIsNeverCutUnder960PixelsAcross() throws {
        // A person across the yard: the card shows 960 by 540 of the picture round them, as it is, not 300 stretched.
        let focus = CGRect(x: 0.7, y: 0.4, width: 0.05, height: 0.2)
        let w = try XCTUnwrap(SubjectCrop.cardWindow(focus: focus, width: 1920, height: 1080))
        XCTAssertEqual(w.width, 960, accuracy: 0.01)
        XCTAssertEqual(w.height, 540, accuracy: 0.01)
        XCTAssertEqual(w.midX, 0.725 * 1920, accuracy: 0.01)
        XCTAssertEqual(w.midY, 0.5 * 1080, accuracy: 0.01)
    }

    func testTheCardGivesALargeSubjectRoomAndStopsAtThePicture() throws {
        let near = try XCTUnwrap(SubjectCrop.cardWindow(focus: CGRect(x: 0.3, y: 0.2, width: 0.3, height: 0.5), width: 1920, height: 1080))
        XCTAssertEqual(near.width, 1920, accuracy: 0.01)          // 2.2 times its size is more than there is
        let mid = try XCTUnwrap(SubjectCrop.cardWindow(focus: CGRect(x: 0.4, y: 0.3, width: 0.3, height: 0.2), width: 1920, height: 1080))
        XCTAssertEqual(mid.width, 0.3 * 1920 * 2.2, accuracy: 0.01)
        XCTAssertEqual(mid.width / mid.height, 16.0 / 9.0, accuracy: 0.001)
        XCTAssertTrue(inside(mid, 1920, 1080))
    }

    func testTheCardAtTheEdgeStaysInsideThePicture() throws {
        for focus in [CGRect(x: 0.96, y: 0.02, width: 0.03, height: 0.1), CGRect(x: 0, y: 0.9, width: 0.04, height: 0.1)] {
            let w = try XCTUnwrap(SubjectCrop.cardWindow(focus: focus, width: 1920, height: 1080))
            XCTAssertTrue(inside(w, 1920, 1080), "\(w)")
            XCTAssertEqual(w.width, 960, accuracy: 0.01)
        }
    }

    func testTheCardWithNobodyPickedOutIsTheWholePicture() throws {
        XCTAssertEqual(try XCTUnwrap(SubjectCrop.cardWindow(focus: nil, width: 1920, height: 1080)), CGRect(x: 0, y: 0, width: 1920, height: 1080))
        // A 4:3 picture: its 16:9 middle.
        let w = try XCTUnwrap(SubjectCrop.cardWindow(focus: nil, width: 1600, height: 1200))
        XCTAssertEqual(w, CGRect(x: 0, y: 150, width: 1600, height: 900))
    }

    func testAPictureTooSmallForACardHasNone() {
        XCTAssertNil(SubjectCrop.cardWindow(focus: nil, width: 640, height: 360))
        XCTAssertNil(SubjectCrop.cardWindow(focus: CGRect(x: 0.4, y: 0.4, width: 0.1, height: 0.2), width: 900, height: 1600))
        // The Mac's 1280 picture has room for one.
        XCTAssertNotNil(SubjectCrop.cardWindow(focus: nil, width: 1280, height: 720))
    }

    // MARK: The fog remover's judgement (App/Shared/PictureTone.swift, linked into this folder)

    /// A picture's brightness counts: each of [parts] is so many pixels spread evenly over the values from...to.
    private func histogram(_ parts: [(from: Int, to: Int, pixels: Int)]) -> [Int] {
        var counts = [Int](repeating: 0, count: 256)
        for p in parts { for v in p.from...p.to { counts[v] += p.pixels / (p.to - p.from + 1) } }
        return counts
    }

    func testAMilkyPictureWithOneDarkThingAndOneBrightThingIsMadeClear() throws {
        // The family's own: a room under night vision, grey all over, a ceiling fan near black and lettering near
        // white. It had "the whole range" by those two, and was sent as it came.
        let milky = histogram([(5, 15, 2_000), (89, 215, 96_000), (245, 252, 2_000)])
        let curve = try XCTUnwrap(PictureTone.curve(milky))
        // The body's darkest part goes well down and its range is spread by about half as much again.
        XCTAssertLessThan(Int(curve[89]), 45)
        XCTAssertGreaterThan(Int(curve[215]) - Int(curve[89]), 180)
        // Nothing is cut off: what's darker and lighter than the body is still told apart, and it never runs backwards.
        XCTAssertLessThan(curve[5], curve[15])
        XCTAssertLessThan(curve[245], curve[252])
        XCTAssertLessThanOrEqual(Int(curve[252]), PictureTone.white)
        for v in 0..<255 { XCTAssertLessThanOrEqual(curve[v], curve[v + 1]) }
    }

    func testAClearPictureIsLeftExactlyAsItIs() {
        XCTAssertNil(PictureTone.curve(histogram([(5, 250, 100_000)])))
        // A body that starts just under the line: not fog.
        XCTAssertNil(PictureTone.curve(histogram([(5, 15, 2_000), (40, 240, 96_000), (245, 252, 2_000)])))
    }

    func testAMilkyPictureWithNothingDarkInItIsSpreadOverTheWholeRangeAsBefore() throws {
        let curve = try XCTUnwrap(PictureTone.curve(histogram([(89, 215, 100_000)])))
        XCTAssertLessThanOrEqual(Int(curve[89]), 6)
        XCTAssertGreaterThanOrEqual(Int(curve[215]), 245)
    }

    func testARoomAtNightWithLampsHasItsMiddleLiftedAndIsNotTakenForFog() throws {
        // Dark all over with a few lights: its body starts dark, so only the middle tones are lifted, as before.
        let night = histogram([(2, 10, 5_000), (8, 120, 90_000), (230, 255, 5_000)])
        let curve = try XCTUnwrap(PictureTone.curve(night))
        XCTAssertEqual(Int(curve[15]), 26, accuracy: 2)
        XCTAssertEqual(Int(curve[120]), 171, accuracy: 2)
        XCTAssertEqual(Int(curve[245]), 253, accuracy: 2)
    }

    // MARK: Somebody in shade (PictureTone.shadeCurve, litFace)

    func testSomebodyInThePorchsShadeAgainstASunlitStreetIsBroughtOut() throws {
        // The family's front door: the visitor dark all through under the porch, the street behind them in the sun.
        let person = histogram([(20, 70, 20_000)])
        let cut = histogram([(20, 70, 20_000), (150, 240, 80_000)])
        let curve = try XCTUnwrap(PictureTone.shadeCurve(after: nil, subject: person, picture: cut))
        // Their middle tone comes well up, never past where it's aimed; the street hardly moves; nothing runs backwards.
        XCTAssertGreaterThan(Int(curve[45]), 70)
        XCTAssertLessThanOrEqual(Int(curve[45]), PictureTone.shadeTo + 2)
        XCTAssertLessThan(Int(curve[230]) - 230, 3)
        XCTAssertEqual(curve[0], 0)
        XCTAssertEqual(curve[255], 255)
        for v in 0..<255 { XCTAssertLessThanOrEqual(curve[v], curve[v + 1]) }
    }

    /// A grey picture, [width] by [height] pixels of [ground], with [blocks] painted on it in turn: each a rectangle
    /// of one brightness, in pixels from the picture's top left.
    private func picture(width: Int, height: Int, ground: UInt8,
                         _ blocks: [(x: Int, y: Int, w: Int, h: Int, grey: UInt8)]) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return nil }
        let rowBytes = ctx.bytesPerRow
        let px = data.bindMemory(to: UInt8.self, capacity: rowBytes * height)
        func paint(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ grey: UInt8) {
            for row in y..<(y + h) where row >= 0 && row < height {
                for column in x..<(x + w) where column >= 0 && column < width {
                    let p = px + row * rowBytes + column * 4
                    p[0] = grey; p[1] = grey; p[2] = grey; p[3] = 255
                }
            }
        }
        paint(0, 0, width, height, ground)
        for b in blocks { paint(b.x, b.y, b.w, b.h, b.grey) }
        return ctx.makeImage()
    }

    /// How bright the pixel of [image] at [x], [y] from its top left is (its red: these pictures are grey).
    private func grey(_ image: CGImage, x: Int, y: Int) -> Int? {
        let w = image.width, h = image.height
        guard x >= 0, y >= 0, x < w, y < h,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let rowBytes = ctx.bytesPerRow
        let px = data.bindMemory(to: UInt8.self, capacity: rowBytes * h)
        return Int(px[y * rowBytes + x * 4])
    }

    /// Somebody standing in a close-up 400 pixels square, in daylight: bright sky along the top, ground as bright as
    /// [ground] (pale paving unless said), a dark coat and dark legs with the ground showing between them, and under
    /// dark hair a face as bright as [head]. `standing` is their rectangle, head to foot.
    private func somebodyStanding(head: UInt8, ground: UInt8 = 140) -> CGImage? {
        picture(width: 400, height: 400, ground: ground, [
            (x: 0, y: 0, w: 400, h: 40, grey: 230),          // the sky
            (x: 186, y: 80, w: 28, h: 40, grey: head),       // their head
            (x: 186, y: 80, w: 28, h: 10, grey: 30),         // its hair
            (x: 150, y: 120, w: 100, h: 140, grey: 20),      // the coat
            (x: 150, y: 260, w: 45, h: 120, grey: 45),       // one leg
            (x: 205, y: 260, w: 45, h: 120, grey: 45),       // and the other
        ])
    }

    private let standing = CGRect(x: 0.375, y: 0.2, width: 0.25, height: 0.75)

    func testSomebodyInTheSunInADarkCoatIsLeftAsTheyAre() throws {
        // A clear picture: dark clothes, a lit face, pale paving round them. The middle of their rectangle is coat
        // and legs, as dark as shade (with a little of the ground between the legs), and by that alone the whole
        // picture was lifted, lighter and flatter. Their head says they're in the sun: it goes out as it came.
        let sun = try XCTUnwrap(somebodyStanding(head: 190))
        XCTAssertNil(PictureTone.clarified(sun, subject: standing))
        XCTAssertNil(PictureTone.clarified(sun))
    }

    func testDarkClothesOnADriveInTheSunAreNotTakenForShade() throws {
        // Seen from behind, their head as dark as their coat, on a drive in the sun (105: asphalt, or a lawn). The
        // head can't say they're in the sun; the picture round them can: it isn't bright, so this isn't shade with
        // daylight behind, and it goes out as it came. (With pale paving round them the same figure is taken for
        // somebody in shade: the test below.)
        let behind = try XCTUnwrap(somebodyStanding(head: 40, ground: 105))
        XCTAssertNil(PictureTone.clarified(behind, subject: standing))
        // Facing the camera, their rectangle drawn a little large (4% more on every side): the head's patch is
        // then a third face, with the drive over it and beside it, and doesn't read as lit. The same.
        let facing = try XCTUnwrap(somebodyStanding(head: 190, ground: 105))
        XCTAssertNil(PictureTone.clarified(facing, subject: CGRect(x: 0.365, y: 0.17, width: 0.27, height: 0.81)))
        XCTAssertNil(PictureTone.clarified(facing))
    }

    func testSomebodyInShadeHeadAndAllIsStillBroughtOut() throws {
        // The first picture with their face as dark as the rest of them: shade, and the dark tones are lifted.
        let shade = try XCTUnwrap(somebodyStanding(head: 40))
        let out = try XCTUnwrap(PictureTone.clarified(shade, subject: standing))
        // Their coat, head and legs come up (20 to 47, 40 to 81, 45 to 88), the ground a little (140 to 162), and
        // the sky stays where it is.
        XCTAssertEqual(try XCTUnwrap(grey(out, x: 200, y: 190)), 47, accuracy: 2)
        XCTAssertEqual(try XCTUnwrap(grey(out, x: 200, y: 100)), 81, accuracy: 2)
        XCTAssertEqual(try XCTUnwrap(grey(out, x: 170, y: 320)), 88, accuracy: 2)
        XCTAssertEqual(try XCTUnwrap(grey(out, x: 20, y: 300)), 162, accuracy: 2)
        XCTAssertEqual(try XCTUnwrap(grey(out, x: 200, y: 20)), 230, accuracy: 2)
        // With nobody pointed out in it, it's a clear picture and stays as it is.
        XCTAssertNil(PictureTone.clarified(shade))
    }

    func testTheHeadIsLookedAtByItself() {
        // The top eighth of their rectangle, its middle third across.
        let head = PictureTone.headPatch(of: standing)
        XCTAssertEqual(head.minX, 0.375 + 0.25 / 3, accuracy: 0.0001)
        XCTAssertEqual(head.width, 0.25 / 3, accuracy: 0.0001)
        XCTAssertEqual(head.minY, 0.2, accuracy: 0.0001)
        XCTAssertEqual(head.height, 0.75 / 8, accuracy: 0.0001)
        // Lit: its middle at `shadeTop` or brighter.
        XCTAssertTrue(PictureTone.litFace(histogram([(150, 220, 1_065)]), through: nil))
        XCTAssertFalse(PictureTone.litFace(histogram([(20, 70, 1_020)]), through: nil))
        XCTAssertTrue(PictureTone.litFace(histogram([(125, 125, 100)]), through: nil))
        XCTAssertFalse(PictureTone.litFace(histogram([(124, 124, 100)]), through: nil))
        // Judged as the picture's own curve leaves it.
        let brighter = (0...255).map { UInt8(min(255, $0 * 2)) }
        XCTAssertFalse(PictureTone.litFace(histogram([(70, 90, 2_100)]), through: nil))
        XCTAssertTrue(PictureTone.litFace(histogram([(70, 90, 2_100)]), through: brighter))
        // A head too small to count says nothing.
        XCTAssertFalse(PictureTone.litFace(histogram([(180, 189, 30)]), through: nil))
    }

    func testASubjectNoDarkerThanThePictureIsLeftAsItIs() {
        // As bright as what's round them.
        XCTAssertNil(PictureTone.shadeCurve(after: nil, subject: histogram([(100, 180, 20_000)]),
                                            picture: histogram([(90, 200, 100_000)])))
        // A night picture, dark all over: lifting it is the whole picture's curve's job, not this one's.
        XCTAssertNil(PictureTone.shadeCurve(after: nil, subject: histogram([(10, 60, 20_000)]),
                                            picture: histogram([(10, 70, 100_000)])))
    }

    func testWithNoDaylightBehindItIsNotShade() {
        // Dark clothes on a drive in the sun: darker than what's round them, which isn't bright (its middle 103).
        XCTAssertNil(PictureTone.shadeCurve(after: nil, subject: histogram([(20, 65, 20_000)]),
                                            picture: histogram([(20, 65, 15_000), (90, 122, 85_000)])))
    }

    func testTheShadeIsJudgedOnThePictureAsItsOwnCurveLeavesIt() throws {
        // A cut its own curve has already cleared: the visitor's tones are read through that curve first, and one
        // that curve brings out of the shade isn't lifted a second time.
        let person = histogram([(20, 70, 20_000)])
        let cut = histogram([(20, 70, 20_000), (150, 240, 80_000)])
        let lifted = (0...255).map { UInt8(min(255, $0 * 3)) }
        XCTAssertNil(PictureTone.shadeCurve(after: lifted, subject: person, picture: cut))
        XCTAssertNotNil(PictureTone.shadeCurve(after: (0...255).map { UInt8($0) }, subject: person, picture: cut))
    }

    func testTheShareOfAPictureUnderABrightness() throws {
        let even = histogram([(0, 99, 100_000)])
        XCTAssertEqual(try XCTUnwrap(PictureTone.middle(even, through: nil)), 49, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(PictureTone.middle(even, through: nil, share: 0.9)), 89, accuracy: 1)
        // Too few pixels to judge by.
        XCTAssertNil(PictureTone.middle(histogram([(0, 9, 30)]), through: nil))
    }
}
