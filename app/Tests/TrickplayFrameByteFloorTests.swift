// Exercise the frame filter with decoded JPEGs independently of the player and preview store.
// xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors \
//   -D TRICKPLAY_BYTEFLOOR_TESTING -parse-as-library \
//   app/SourcesShared/ScrubThumbnails.swift app/Tests/TrickplayFrameByteFloorTests.swift \
//   -o /tmp/trickplay-byte-floor-tests && /tmp/trickplay-byte-floor-tests
//
import CoreGraphics
import ImageIO
import Foundation

@main
private enum TrickplayFrameByteFloorTests {
    nonisolated(unsafe) private static var passed = 0

    static func main() {
        testFloorConstantIsExactlyEightThousand()
        testSmallRenderedCaptures()
        testNonSamplerPathDropsBelowFloor()
        testNonSamplerPathKeepsAtOrAboveFloor()
        testNonSamplerPathDropsTypicalBlackTile()
        testLargeFrameOverridesSampler()
        testDropsOnlyWhenBothSmallAndSamplerBlack()
        print("TrickplayFrameByteFloorTests: \(passed)/\(passed) passed")
    }

    private static func testSmallRenderedCaptures() {
        // Save a low-detail picture and decode it just like an ordinary compact player capture.
        func jpeg(_ level: CGFloat, coloured: Bool) -> (Int, CGImage) {
            let ctx = CGContext(data: nil, width: 480, height: 270, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
            ctx.setFillColor(red: level, green: level, blue: level, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 480, height: 270))
            if coloured {
                ctx.setFillColor(red: 0.85, green: 0.34, blue: 0.1, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 40, width: 480, height: 180))
            }
            let data = NSMutableData()
            let writer = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
            CGImageDestinationAddImage(writer, ctx.makeImage()!, nil)
            precondition(CGImageDestinationFinalize(writer))
            let source = CGImageSourceCreateWithData(data, nil)!
            return (data.length, CGImageSourceCreateImageAtIndex(source, 0, nil)!)
        }
        let alphaFirst = CGContext(data: nil, width: 48, height: 27, bitsPerComponent: 8,
            bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)!
        alphaFirst.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        alphaFirst.fill(CGRect(x: 0, y: 0, width: 48, height: 27))
        expect(!TrickplayFrameByteFloor.keepCapture(byteCount: 2800) { alphaFirst.makeImage() },
            "opaque alpha and row padding must not count as brightness")
        alphaFirst.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        alphaFirst.fill(CGRect(x: 0, y: 0, width: 48, height: 27))
        expect(TrickplayFrameByteFloor.keepCapture(byteCount: 2800) { alphaFirst.makeImage() },
            "a blue frame must not lose its last channel")
        let colour = jpeg(0, coloured: true)
        let black = jpeg(0, coloured: false)
        let dark = jpeg(0.04, coloured: false)
        var sampled = false
        let detailed = TrickplayFrameByteFloor.keepCapture(byteCount: 8000) {
            sampled = true
            return black.1
        }
        expect(detailed && !sampled, "the fast path must not request pixels")
        for sample in [colour, black, dark] {
            expect(sample.0 < TrickplayFrameByteFloor.nonBlackByteFloor, "fixture must exercise the small tile path")
        }
        expect(TrickplayFrameByteFloor.keepCapture(byteCount: colour.0) { colour.1 }, "retain a small rendered frame")
        expect(!TrickplayFrameByteFloor.keepCapture(byteCount: black.0) { black.1 }, "discard blank output")
        expect(!TrickplayFrameByteFloor.keepCapture(byteCount: dark.0) { dark.1 }, "discard near-black output")
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard condition() else {
            fatalError("\(file):\(line): \(message)")
        }
        passed += 1
    }

    /// The floor is the single lever separating a real detailed frame (tens of KB) from a black or unrendered
    /// tile (~2-4 KB). Pin it so a future edit that changes the number has to change this test too.
    private static func testFloorConstantIsExactlyEightThousand() {
        expect(
            TrickplayFrameByteFloor.nonBlackByteFloor == 8000,
            "floor drifted from 8000 to \(TrickplayFrameByteFloor.nonBlackByteFloor)"
        )
    }

    /// Size alone cannot establish that a small frame is usable.
    private static func testNonSamplerPathDropsBelowFloor() {
        let floor = TrickplayFrameByteFloor.nonBlackByteFloor
        expect(!TrickplayFrameByteFloor.keepBySize(byteCount: floor - 1),
               "a frame one byte under the floor must be dropped (kept=false)")
        expect(!TrickplayFrameByteFloor.keepBySize(byteCount: 0),
               "a zero-byte frame must be dropped")
        expect(!TrickplayFrameByteFloor.keepBySize(byteCount: 1),
               "a 1-byte frame must be dropped")
    }

    /// The complementary half: a real detailed frame at or above the floor is kept, no sampler needed.
    private static func testNonSamplerPathKeepsAtOrAboveFloor() {
        let floor = TrickplayFrameByteFloor.nonBlackByteFloor
        expect(TrickplayFrameByteFloor.keepBySize(byteCount: floor),
               "a frame exactly at the floor must be kept (kept=true)")
        expect(TrickplayFrameByteFloor.keepBySize(byteCount: floor + 1),
               "a frame one byte over the floor must be kept")
        expect(TrickplayFrameByteFloor.keepBySize(byteCount: 42_000),
               "a real tens-of-KB frame must be kept")
    }

    /// A representative 2.8 KB black tile, the exact size the fix description cites as slipping into the pool
    /// before this change, is dropped without pixel evidence.
    private static func testNonSamplerPathDropsTypicalBlackTile() {
        expect(!TrickplayFrameByteFloor.keepBySize(byteCount: 2_800),
               "a typical ~2.8 KB black tile must be dropped without pixel evidence")
    }

    /// Sampled rule: the size floor overrides a misfiring sampler, so a large frame the crude sampler wrongly
    /// calls black is still kept. This is the `bigEnoughToBeReal || !samplerBlack` semantics.
    private static func testLargeFrameOverridesSampler() {
        let floor = TrickplayFrameByteFloor.nonBlackByteFloor
        expect(TrickplayFrameByteFloor.keep(byteCount: floor, samplerBlack: true),
               "a large frame the sampler flags black must still be kept")
        expect(TrickplayFrameByteFloor.keep(byteCount: 42_000, samplerBlack: true),
               "a real tens-of-KB frame is kept regardless of the sampler")
    }

    /// Sampled rule: the only frame that drops is one both under the floor AND the sampler calls black; a small
    /// frame the sampler does not call black is kept.
    private static func testDropsOnlyWhenBothSmallAndSamplerBlack() {
        expect(!TrickplayFrameByteFloor.keep(byteCount: 2_800, samplerBlack: true),
               "a small frame the sampler calls black must be dropped")
        expect(TrickplayFrameByteFloor.keep(byteCount: 2_800, samplerBlack: false),
               "a small frame the sampler does not call black must be kept")
    }
}
