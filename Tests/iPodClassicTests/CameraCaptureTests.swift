import XCTest
import UIKit
@testable import iPodClassic

/// CameraCapture pipeline tests.
///
/// The regression these guard against: AVFoundation stills arrive as
/// sensor-landscape buffers with the display orientation in
/// `imageOrientation`, so `image.size` is already swapped while
/// `image.cgImage` is not. Any crop that mixes the two spaces saves a
/// portrait photo for a landscape viewfinder. The pipeline must yield an
/// UPRIGHT image at exactly the framing ratio, cropping the centered band
/// the viewfinder's aspect-fill showed, mirroring front-lens shots.
final class CameraCaptureTests: XCTestCase {
    // MARK: Helpers

    /// Builds a solid-color CGImage.
    private func solid(_ width: Int, _ height: Int, _ color: (CGFloat, CGFloat, CGFloat)) -> CGImage {
        context(width, height) { ctx, size in
            ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// Builds a CGImage by drawing into a fresh bitmap context.
    private func context(_ width: Int, _ height: Int, _ draw: (CGContext, CGSize) -> Void) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        draw(ctx, CGSize(width: width, height: height))
        return ctx.makeImage()!
    }

    /// Stripe palette for the synthetic sources. Green is always the
    /// MIDDLE half; red/blue the outer quarters — every orientation and
    /// crop assertion lands on the centered band, which is exactly what
    /// the viewfinder's aspect-fill composes.
    private let red = (CGFloat(0.9), CGFloat(0.1), CGFloat(0.1))
    private let green = (CGFloat(0.1), CGFloat(0.8), CGFloat(0.1))
    private let blue = (CGFloat(0.1), CGFloat(0.1), CGFloat(0.9))

    /// Sensor-landscape buffer whose COLUMNS run red | green | blue
    /// (25/50/25 — contiguous, the whole canvas covered; a partial fill
    /// leaves a zeroed black band that reads as a pipeline bug). Whatever
    /// 90° rotation a UIImage orientation applies, the stored middle half
    /// becomes the upright middle band — so a center-crop of the
    /// normalized image must land on green without needing to know the
    /// rotation's direction.
    private func sensorLandscape() -> CGImage {
        context(1200, 900) { ctx, size in
            let fractions: [(CGFloat, CGFloat, (CGFloat, CGFloat, CGFloat))] = [
                (0.0, 0.25, red), (0.25, 0.50, green), (0.75, 0.25, blue),
            ]
            for (start, width, color) in fractions {
                ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
                ctx.fill(CGRect(x: size.width * start, y: 0, width: size.width * width, height: size.height))
            }
        }
    }

    /// Samples one pixel of an image (top-left origin, integer
    /// coordinates) into (r, g, b) 0–1 values.
    ///
    /// The 1×1-context offset draw samples with NO net flip (verified
    /// against a known 4×3 grid); a full-size `ctx.draw` reads the image
    /// vertically flipped — the classic `CGContextDrawImage` gotcha — so
    /// don't swap this for the "obvious" full-canvas version.
    private func pixel(_ image: UIImage, _ x: Int, _ y: Int) -> (Double, Double, Double) {
        guard let cg = image.cgImage else { return (-1, -1, -1) }
        let ctx = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.interpolationQuality = .none
        // Draw offset so image pixel (x, y) lands in the 1×1 context.
        ctx.draw(cg, in: CGRect(x: -CGFloat(x), y: -CGFloat(y), width: CGFloat(cg.width), height: CGFloat(cg.height)))
        guard let data = ctx.data else { return (-1, -1, -1) }
        let p = data.assumingMemoryBound(to: UInt8.self)
        return (Double(p[0]) / 255, Double(p[1]) / 255, Double(p[2]) / 255)
    }

    /// Asserts a pixel is the given color within ±0.02 per channel.
    private func assertColor(
        _ got: (Double, Double, Double), _ want: (CGFloat, CGFloat, CGFloat),
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(got.0, Double(want.0), accuracy: 0.02, file: file, line: line)
        XCTAssertEqual(got.1, Double(want.1), accuracy: 0.02, file: file, line: line)
        XCTAssertEqual(got.2, Double(want.2), accuracy: 0.02, file: file, line: line)
    }

    // MARK: The reported bug — 16:9 composed horizontal, saved vertical

    func testSixteenNineBackCameraStaysLandscape() {
        // AVFoundation portrait still from the back lens: sensor-landscape
        // pixels (1200×900) + EXIF orientation .right — exactly what
        // capture(flashMode:) hands the pipeline on a portrait device.
        let raw = UIImage(cgImage: sensorLandscape(), scale: 1, orientation: .right)
        let out = CameraCapture.processedStill(raw, ratio: 16.0 / 9.0, mirrored: false)

        XCTAssertEqual(out.imageOrientation, .up)
        // Upright frame is 900×1200 portrait; a 16:9 center-crop keeps the
        // full width and cuts height → landscape 900×508 (506.25 grows to
        // 508 via the integral-pixel crop). (The pre-fix crop produced a
        // 506×900 portrait image — the reported bug.)
        XCTAssertEqual(out.size.width, 900)
        XCTAssertEqual(out.size.height, 508, accuracy: 2)
        XCTAssertEqual(out.size.width / out.size.height, 16.0 / 9.0, accuracy: 0.02)
        // Content: the centered band — the upright middle half, all green.
        assertColor(pixel(out, 5, 5), green)
        assertColor(pixel(out, 894, 5), green)
        assertColor(pixel(out, 450, 250), green)
        assertColor(pixel(out, 450, 500), green)
    }

    func testSquareBackCameraStaysSquareAndCentered() {
        let raw = UIImage(cgImage: sensorLandscape(), scale: 1, orientation: .right)
        let out = CameraCapture.processedStill(raw, ratio: 1, mirrored: false)

        XCTAssertEqual(out.imageOrientation, .up)
        XCTAssertEqual(out.size.width, 900)
        XCTAssertEqual(out.size.height, 900, accuracy: 1)
        // Square crop of the 900×1200 upright frame: centered vertically.
        // The middle half spans upright rows 300…900; a 900-tall center
        // crop reaches rows 150…1050, so only the CENTER row must be green.
        assertColor(pixel(out, 450, 450), green)
    }

    // MARK: Viewfinder WYSIWYG across ratios on an upright still

    func testUprightSourceCropsToEachRatio() {
        // Upright 3:4 portrait: top quarter red, middle half green,
        // bottom quarter blue (contiguous — no zeroed band).
        let source = context(900, 1200) { ctx, size in
            let fractions: [(CGFloat, CGFloat, (CGFloat, CGFloat, CGFloat))] = [
                (0.0, 0.25, red), (0.25, 0.50, green), (0.75, 0.25, blue),
            ]
            for (start, height, color) in fractions {
                ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
                ctx.fill(CGRect(x: 0, y: size.height * start, width: size.width, height: size.height * height))
            }
        }
        let raw = UIImage(cgImage: source, scale: 1, orientation: .up)

        // 16:9 cuts height only: full width, landscape, inside the green
        // middle half (506.25 → 508 via the integral-pixel crop).
        let wide = CameraCapture.processedStill(raw, ratio: 16.0 / 9.0, mirrored: false)
        XCTAssertEqual(wide.size.width, 900)
        XCTAssertEqual(wide.size.height, 508, accuracy: 2)
        assertColor(pixel(wide, 450, 250), green)

        // 1:1 keeps the centered square.
        let square = CameraCapture.processedStill(raw, ratio: 1, mirrored: false)
        XCTAssertEqual(square.size.width, 900)
        XCTAssertEqual(square.size.height, 900, accuracy: 1)

        // 4:3 is WIDER than this 3:4 source, so the crop cuts height →
        // 900×676 landscape with the centered band.
        let same = CameraCapture.processedStill(raw, ratio: 4.0 / 3.0, mirrored: false)
        XCTAssertEqual(same.size.width, 900)
        XCTAssertEqual(same.size.height, 676, accuracy: 2)
        assertColor(pixel(same, 450, 337), green)
    }

    // MARK: Mirroring (front lens matches the mirrored preview)

    func testMirrorFlipsLeftRight() {
        // Left half red, right half blue, at the preview's ratio.
        let source = context(1200, 900) { ctx, size in
            ctx.setFillColor(red: red.0, green: red.1, blue: red.2, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
            ctx.setFillColor(red: blue.0, green: blue.1, blue: blue.2, alpha: 1)
            ctx.fill(CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height))
        }
        let raw = UIImage(cgImage: source, scale: 1, orientation: .up)

        let plain = CameraCapture.processedStill(raw, ratio: 4.0 / 3.0, mirrored: false)
        assertColor(pixel(plain, 100, 450), red)
        assertColor(pixel(plain, 1100, 450), blue)

        let flipped = CameraCapture.processedStill(raw, ratio: 4.0 / 3.0, mirrored: true)
        assertColor(pixel(flipped, 100, 450), blue)
        assertColor(pixel(flipped, 1100, 450), red)
    }

    func testMirrorPlusRotation() {
        // Front-lens style delivery: rotated buffer AND mirrored flag.
        let raw = UIImage(cgImage: sensorLandscape(), scale: 1, orientation: .rightMirrored)
        let out = CameraCapture.processedStill(raw, ratio: 16.0 / 9.0, mirrored: true)
        XCTAssertEqual(out.imageOrientation, .up)
        XCTAssertEqual(out.size.width, 900)
        XCTAssertEqual(out.size.height, 508, accuracy: 2)
        assertColor(pixel(out, 450, 250), green)
    }

    // MARK: Every delivered orientation normalizes upright

    func testAllOrientationsNormalizeUprightAtRatio() {
        let stored = sensorLandscape()
        let orientations: [UIImage.Orientation] = [
            .up, .down, .left, .right, .upMirrored, .downMirrored, .leftMirrored, .rightMirrored,
        ]
        for orientation in orientations {
            // .left/.right (and their mirrors) swap axes for display: the
            // upright frame is 900 wide. The .up/.down family keeps the
            // stored 1200×900 geometry as-is. The crop never GROWS a
            // dimension, so the expected width is capped by the upright
            // height at the ratio (square crops of a landscape frame cut
            // width).
            let swaps = [.left, .right, .leftMirrored, .rightMirrored].contains(orientation)
            let uprightWidth: CGFloat = swaps ? 900 : 1200
            let uprightHeight: CGFloat = swaps ? 1200 : 900
            for ratio in [CGFloat(1), 4.0 / 3.0, 16.0 / 9.0] {
                let raw = UIImage(cgImage: stored, scale: 1, orientation: orientation)
                let out = CameraCapture.processedStill(raw, ratio: ratio, mirrored: false)
                XCTAssertEqual(out.imageOrientation, .up, "orientation \(orientation.rawValue)")
                XCTAssertEqual(out.size.width, min(uprightWidth, uprightHeight * ratio), "orientation \(orientation.rawValue) ratio \(ratio)")
                XCTAssertEqual(out.size.width / out.size.height, Double(ratio), accuracy: 0.02,
                               "orientation \(orientation.rawValue) ratio \(ratio)")
                // The crop's center column is the upright middle band —
                // green for both the swapped and unswapped families.
                if ratio > 1 {
                    assertColor(pixel(out, Int(out.size.width / 2), Int(out.size.height / 2)), green)
                }
            }
        }
    }

    // MARK: normalized invariants

    func testNormalizedUpImageReturnsSameObject() {
        let image = UIImage(cgImage: solid(10, 10, green), scale: 1, orientation: .up)
        XCTAssertTrue(CameraCapture.normalized(image) === image)
    }

    func testNormalizedBakesOrientationIntoPixels() {
        // .right: `size` is the swapped display size while cgImage stays
        // sensor-landscape; normalized must reconcile them.
        let raw = UIImage(cgImage: sensorLandscape(), scale: 1, orientation: .right)
        XCTAssertEqual(raw.size, CGSize(width: 900, height: 1200))

        let out = CameraCapture.normalized(raw)
        XCTAssertEqual(out.imageOrientation, .up)
        XCTAssertEqual(out.size, CGSize(width: 900, height: 1200))
        XCTAssertEqual(out.cgImage?.width, 900)
        XCTAssertEqual(out.cgImage?.height, 1200)
    }

    // MARK: Crop invariants

    func testCropRequiresNoUpscaling() {
        // Cropping never grows a dimension: a 1:1 crop of a wide source
        // cuts width, of a tall source cuts height.
        let wide = UIImage(cgImage: solid(1600, 900, green), scale: 1, orientation: .up)
        let a = CameraCapture.crop(wide, toRatio: 1)
        XCTAssertEqual(a.size.width, 900)
        XCTAssertEqual(a.size.height, 900, accuracy: 1)

        let tall = UIImage(cgImage: solid(900, 1600, green), scale: 1, orientation: .up)
        let b = CameraCapture.crop(tall, toRatio: 1)
        XCTAssertEqual(b.size.width, 900)
        XCTAssertEqual(b.size.height, 900, accuracy: 1)
    }
}
