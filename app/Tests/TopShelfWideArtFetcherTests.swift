// TopShelfWideArtFetcherTests: a standalone, runnable verification of `SourcesTV/TopShelfWideArtFetcher.swift`,
// the piece of the Apple TV Top Shelf that downloads one wide image, checks it and writes it as a JPEG for the
// writer to commit. It proves the parts that decide anything without a request: the size read from an image's
// header with its orientation applied, the one re-encode to JPEG and its width bound, how a response's head and
// its whole body end, the decode queue and the ticket a cancellation ends a decode through, the session the
// fetcher asks through, and the delegate that admits a redirect.
//
// Like the other Top Shelf slices this compiles the REAL sources beside it. The fetcher names the snapshot
// contract, the plan's rule for a wide image and the shared redirect budget, so all four are compiled together.
// Run it with:
//
//     mkdir -p app/build/top-shelf-wide-art-tests
//     swiftc -strict-concurrency=complete -warnings-as-errors \
//         app/SourcesShared/TopShelfSnapshot.swift app/SourcesShared/TopShelfPlan.swift \
//         app/SourcesShared/TraktArtworkPolicy.swift app/SourcesTV/TopShelfWideArtFetcher.swift \
//         app/Tests/TopShelfWideArtFetcherTests.swift -o app/build/top-shelf-wide-art-tests/top-shelf-wide-art
//     (cd app/build/top-shelf-wide-art-tests && ./top-shelf-wide-art)
//
// No check makes a request. Only synthetic cache fixtures touch disk. Every image is drawn with CoreGraphics and encoded
// with ImageIO. The redirect checks hand the delegate tasks that were created and never started, on hosts
// under the reserved `.invalid` name, and `fetch` itself is never called.

import CoreGraphics
import Foundation
import ImageIO

@main
@MainActor
enum TopShelfWideArtFetcherTests {

    static var failures = 0
    static var checks = 0

    static func check(_ condition: Bool, _ what: String) {
        checks += 1
        if condition {
            print("  ok    \(what)")
        } else {
            failures += 1
            print("  FAIL  \(what)")
        }
    }

    static func section(_ title: String) { print("\n\(title)") }

    static func main() {

typealias Fetcher = TopShelfWideArtFetcher
typealias End = TopShelfPlan.WideFetchEnd

/// An image of `width` by `height` stored pixels, in the given type, with an EXIF orientation when one is
/// given. The pixels are a two-colour split so an encoder has something to compress. Nil only when the
/// system cannot draw or encode it, which every check below treats as a failure of its own.
func image(_ width: Int, _ height: Int, type: String = "public.png", orientation: Int? = nil, clear: Bool = false) -> Data? {
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.setFillColor(red: 0.1, green: 0.2, blue: 0.6, alpha: clear ? 0 : 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(red: 0.9, green: 0.5, blue: 0.1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 3))
    guard let drawn = context.makeImage() else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, type as CFString, 1, nil) else {
        return nil
    }
    let properties: [CFString: Any] = orientation.map { (value: Int) -> [CFString: Any] in
        [kCGImagePropertyOrientation: value]
    } ?? [:]
    CGImageDestinationAddImage(destination, drawn, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return output as Data
}

/// The type, stored pixel size and orientation tag of encoded bytes, read back with ImageIO.
func inspect(_ data: Data?) -> (type: String, width: Int, height: Int, orientation: Int)? {
    guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
          let type = CGImageSourceGetType(source) as String?,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
    return (type, width, height, properties[kCGImagePropertyOrientation] as? Int ?? 1)
}

func size(_ data: Data?) -> (width: Int, height: Int)? {
    data.flatMap { Fetcher.pixelSize(of: $0) }
}

func same(_ size: (width: Int, height: Int)?, _ width: Int, _ height: Int) -> Bool {
    size?.width == width && size?.height == height
}

func isJPEG(_ data: Data?) -> Bool {
    guard let data, data.count > 3 else { return false }
    return data.prefix(3) == Data([0xff, 0xd8, 0xff]) && inspect(data)?.type == "public.jpeg"
}

let landscape = image(1920, 1080)
let large = image(4000, 2250)
let poster = image(600, 900)
let narrow = image(1000, 562)
let turnedToPortrait = image(1920, 1080, type: "public.jpeg", orientation: 6)
let turnedToLandscape = image(1080, 1920, type: "public.jpeg", orientation: 8)
let upsideDown = image(1920, 1080, type: "public.jpeg", orientation: 3)
let animatedType = image(1920, 1080, type: "com.compuserve.gif")
let tiff = image(1920, 1080, type: "public.tiff")
let notAnImage = Data("<html><body>Not found</body></html>".utf8)

section("fixtures")
check(landscape != nil && large != nil && poster != nil && narrow != nil && turnedToPortrait != nil
          && turnedToLandscape != nil && upsideDown != nil && animatedType != nil && tiff != nil,
      "every fixture image is drawn and encoded in memory")
check(inspect(turnedToPortrait).map { $0.width == 1920 && $0.height == 1080 && $0.orientation == 6 } == true,
      "the turned fixture stores landscape pixels with an orientation tag that shows them as portrait")

// MARK: Bounds

section("bounds")
check(Fetcher.maxSourceBytes == 8 * 1024 * 1024, "at most 8 MiB is read from one response")
check(Fetcher.maxSourceBytes == TopShelfPlan.maxWideSourceBytes,
      "the read cap is the plan's cap, so the fetcher and the rule agree on what is too large")
check(Fetcher.maxPixelWidth == 3840, "a stored image is at most 3840 pixels wide")
check(Fetcher.maxSourcePixels > 4000 * 2250 && Fetcher.maxSourcePixels < 7680 * 4320,
      "a 4K backdrop is decoded and an 8K one is refused before it is decoded")
check(Fetcher.storedPixelWidth(forDisplayWidth: 1920) == 1920,
      "an Apple TV showing 1080p stores 1920 pixels wide, never a 4K image it cannot show")
check(Fetcher.storedPixelWidth(forDisplayWidth: 3840) == 3840, "an Apple TV showing 4K stores 3840 pixels wide")
check(Fetcher.storedPixelWidth(forDisplayWidth: 7680) == 3840, "a wider display still stores at most 3840")
check(Fetcher.storedPixelWidth(forDisplayWidth: 1280) == 1920 && Fetcher.storedPixelWidth(forDisplayWidth: 0) == 1920,
      "a narrower or unknown display stores 1920, the width the Top Shelf is drawn at on the smallest Apple TV")

// MARK: Pixel size

section("pixel size, read from the header with the orientation applied")
check(same(size(landscape), 1920, 1080), "a 1920 by 1080 PNG reads 1920 by 1080")
check(same(size(poster), 600, 900), "a 600 by 900 poster reads 600 by 900")
check(same(size(turnedToPortrait), 1080, 1920),
      "landscape pixels tagged to show as portrait read as portrait")
check(same(size(turnedToLandscape), 1920, 1080),
      "portrait pixels tagged to show as landscape read as landscape")
check(same(size(upsideDown), 1920, 1080), "a half turn keeps the width and the height")
check(size(notAnImage) == nil, "bytes that are not an image give no size")
check(size(Data()) == nil, "no bytes give no size")
check(landscape.map { size($0.prefix(24)) == nil } == true, "a PNG cut off inside its header gives no size")
check(size(tiff) == nil, "a type the fetcher does not decode gives no size")
check(size(animatedType) == nil, "an animated image type gives no size")

section("the first bytes decide whether ImageIO reads a body at all")
func bytes(_ values: [UInt8]) -> Data { Data(values) }
func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }
let heifBrands = ["heic", "heix", "mif1", "msf1", "heim", "heis", "hevc"]
check(landscape.map(Fetcher.hasDecodableSignature) == true, "a PNG is read")
check(Fetcher.encodeJPEG(landscape ?? Data(), maxPixelWidth: 1920).map(Fetcher.hasDecodableSignature) == true,
      "a JPEG is read")
check(Fetcher.hasDecodableSignature(bytes(ascii("RIFF") + [0x24, 0, 0, 0] + ascii("WEBPVP8 "))), "a WebP is read")
check(heifBrands.allSatisfy { (brand: String) -> Bool in
          Fetcher.hasDecodableSignature(bytes([0, 0, 0, 0x18] + ascii("ftyp" + brand) + [0, 0, 0, 0]))
      }, "a HEIF file of every image brand is read")
check(animatedType.map(Fetcher.hasDecodableSignature) == false, "a GIF is never handed to ImageIO, however many frames it has")
check(tiff.map(Fetcher.hasDecodableSignature) == false, "a TIFF is never handed to ImageIO")
check(!Fetcher.hasDecodableSignature(notAnImage), "a page is never handed to ImageIO")
check(!Fetcher.hasDecodableSignature(Data()) && !Fetcher.hasDecodableSignature(bytes([0xFF, 0xD8])),
      "a body too short for any signature is never handed to ImageIO")
check(!Fetcher.hasDecodableSignature(bytes(ascii("RIFF") + [0x24, 0, 0, 0] + ascii("WAVEfmt "))),
      "a RIFF file that is not WebP is never handed to ImageIO")
check(!Fetcher.hasDecodableSignature(bytes([0, 0, 0, 0x18] + ascii("ftypavif") + [0, 0, 0, 0]))
          && !Fetcher.hasDecodableSignature(bytes([0, 0, 0, 0x18] + ascii("ftypmp42") + [0, 0, 0, 0])),
      "a file of another ftyp brand, an AVIF or a video, is never handed to ImageIO")
check(examined(animatedType, type: "image/gif").end == .refusedType, "a GIF body is refused for its type")

// MARK: Re-encoding

section("one re-encode to JPEG, no wider than the bound, orientation applied")
let encodedLandscape = landscape.flatMap { Fetcher.encodeJPEG($0, maxPixelWidth: Fetcher.maxPixelWidth) }
check(isJPEG(encodedLandscape), "a 1920 by 1080 PNG comes back as JPEG")
check(inspect(encodedLandscape).map { $0.width == 1920 && $0.height == 1080 } == true,
      "an image narrower than the bound keeps its size and is never enlarged")
let encodedLarge = large.flatMap { Fetcher.encodeJPEG($0, maxPixelWidth: Fetcher.maxPixelWidth) }
check(isJPEG(encodedLarge), "a 4000 by 2250 image comes back as JPEG")
check(inspect(encodedLarge).map { $0.width == 3840 && $0.height == 2160 } == true,
      "a 4000 by 2250 image comes back 3840 by 2160")
let encodedTurned = turnedToLandscape.flatMap { Fetcher.encodeJPEG($0, maxPixelWidth: Fetcher.maxPixelWidth) }
check(inspect(encodedTurned).map { $0.width == 1920 && $0.height == 1080 && $0.orientation == 1 } == true,
      "portrait pixels tagged as landscape are turned into landscape pixels with no orientation left to apply")
let smaller = landscape.flatMap { Fetcher.encodeJPEG($0, maxPixelWidth: 1280) }
check(inspect(smaller).map { $0.width == 1280 && $0.height == 720 } == true,
      "the bound is the one the caller passes")
check(landscape.map { Fetcher.encodeJPEG($0, maxPixelWidth: 0) == nil } == true, "a bound of zero encodes nothing")
check(Fetcher.encodeJPEG(notAnImage, maxPixelWidth: Fetcher.maxPixelWidth) == nil, "bytes that are not an image encode nothing")
check(tiff.map { Fetcher.encodeJPEG($0, maxPixelWidth: Fetcher.maxPixelWidth) == nil } == true,
      "a type the fetcher does not decode encodes nothing")

// MARK: The head of a response

section("the title is composited above the app row only with usable logo art")
if let wide = landscape, let logo = image(720, 240, clear: true),
   let plain = Fetcher.encodeJPEG(wide, maxPixelWidth: 1920),
   let branded = Fetcher.encodeJPEG(wide, maxPixelWidth: 1920, logo: logo) {
    check(branded != plain && isJPEG(branded) && same(size(branded), 1920, 1080),
          "one full-width JPEG includes the artwork and a transparent title mark")
    for bad in [notAnImage, poster, image(720, 240, type: "public.jpeg"), animatedType, Data(count: 1_048_577)] {
        check(Fetcher.encodeJPEG(wide, maxPixelWidth: 1920, logo: bad) == nil,
              "rejecting a bad logo never caches a plain image in the branded slot")
    }
    let slot = Fetcher.logoFrame(backdrop: CGSize(width: 1920, height: 1080), logo: CGSize(width: 720, height: 240))
    check(slot.minX >= 96 && slot.maxX < 960 && slot.minY >= 540 && slot.maxY < 1026
            && abs(slot.width / slot.height - 3) < 0.001,
          "the logo stays in the left safe area above the app row without distortion")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("source.jpg"), link = folder.appendingPathComponent("link.jpg")
        try plain.write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        check(Fetcher.readBackdrop(file) == plain && Fetcher.readBackdrop(link) == nil,
              "a regular backdrop can be decorated while a shared-group symlink cannot be followed")
        try Data(count: TopShelfSnapshot.maxWideArtworkBytes + 1).write(to: file)
        check(Fetcher.readBackdrop(file) == nil, "reject an oversized cache file before decoding")
    } catch {
        check(false, "cache read fixture: \(error)")
    }
    let ticket = Fetcher.DecodeTicket()
    ticket.cancel()
    check(Fetcher.examine(statusCode: 200, mimeType: "image/png", body: wide,
                          maxPixelWidth: 1920, logo: logo, ticket: ticket).end == .cancelled,
          "a cancelled pass cannot deliver a branded image")
} else {
    check(false, "a clear logo and a wide background encode together")
}

// A flat field makes it possible to measure the actual rendered ink after JPEG compression.
func field(_ width: Int, _ height: Int, gray: CGFloat, mark: CGRect? = nil) -> Data? {
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.setFillColor(gray: gray, alpha: 1)
    context.fill(mark ?? CGRect(x: 0, y: 0, width: width, height: height))
    let bytes = NSMutableData()
    let format = mark == nil ? "public.jpeg" : "public.png"
    guard let drawn = context.makeImage(),
          let output = CGImageDestinationCreateWithData(bytes, format as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(output, drawn, nil)
    return CGImageDestinationFinalize(output) ? bytes as Data : nil
}

// Measure in a fixed 480 by 270 raster with a top-left origin. Count white or coloured ink on neutral fields.
func ink(_ jpeg: Data?) -> CGRect {
    guard let jpeg, let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let context = CGContext(data: nil, width: 480, height: 270, bitsPerComponent: 8, bytesPerRow: 480 * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
          let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return .zero }
    context.draw(image, in: CGRect(x: 0, y: 0, width: 480, height: 270))
    var bounds = CGRect.null
    for i in 0..<(480 * 270) {
        let r = pixels[i * 4], g = pixels[i * 4 + 1], b = pixels[i * 4 + 2]
        if max(r, g, b) > 240 || max(r, g, b) - min(r, g, b) > 64 {
            bounds = bounds.union(CGRect(x: i % 480, y: i / 480, width: 1, height: 1))
        }
    }
    return bounds.isNull ? .zero : bounds
}

section("real logos use visible artwork, independent of padding and colour")
if let black = field(1920, 1080, gray: 0), let bright = field(1920, 1080, gray: 0.8) {
    for (background, shade) in [(black, CGFloat(0)), (bright, CGFloat(1))] {
        let padded = field(720, 320, gray: shade, mark: CGRect(x: 250, y: 60, width: 180, height: 45))
        let mark = ink(Fetcher.encodeJPEG(background, maxPixelWidth: 1920, logo: padded))
        check(mark.minX >= 26 && mark.maxX <= 182 && mark.width >= 135 && mark.height >= 32
                && mark.maxY <= 131 && mark.minY >= 84,
              "a padded logo keeps its visible size and contrast over a matching field")
    }
    for empty in [CGRect.zero, CGRect(x: 360, y: 160, width: 1, height: 1)] {
        let blank = field(720, 320, gray: 1, mark: empty)
        check(blank != nil && Fetcher.encodeJPEG(bright, maxPixelWidth: 1920, logo: blank) == nil,
              "empty artwork or one stray pixel cannot take the branded slot")
    }
} else {
    check(false, "flat backdrop fixtures")
}

section("a body is read into one byte buffer, up to the cap")
struct Zeros: AsyncSequence, Sendable {
    typealias Element = UInt8
    let count: Int
    struct AsyncIterator: AsyncIteratorProtocol {
        var left: Int
        mutating func next() async -> UInt8? {
            guard left > 0 else { return nil }
            left -= 1
            return 0
        }
    }
    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(left: count) }
}
final class BodyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Fetcher.BodyRead?
    func set(_ read: Fetcher.BodyRead?) { lock.lock(); stored = read; lock.unlock() }
    var value: Fetcher.BodyRead? { lock.lock(); defer { lock.unlock() }; return stored }
}
func readZeros(_ count: Int, cancelledFirst: Bool = false) -> Fetcher.BodyRead? {
    let box = BodyBox()
    let done = DispatchSemaphore(value: 0)
    let task = Task.detached { () async -> Void in
        if cancelledFirst { while !Task.isCancelled { await Task.yield() } }
        box.set(try? await Fetcher.readBody(Zeros(count: count), expectedLength: Int64(count)))
        done.signal()
    }
    if cancelledFirst { task.cancel() }
    done.wait()
    return box.value
}
check(readZeros(3) == .complete(Data([0, 0, 0])), "a short body is read whole")
check(readZeros(Fetcher.maxSourceBytes) == .complete(Data(count: Fetcher.maxSourceBytes)), "a body of exactly the cap is read whole")
check(readZeros(Fetcher.maxSourceBytes + 1) == .tooLarge, "a body one byte over the cap is refused before it is read whole")
check(readZeros(3, cancelledFirst: true) == .cancelled, "a cancelled task stops reading")

section("the head of a response")
section("optional logo misses respect the artwork retry policy")
for (code, expected) in [(404, End.refusedStatus), (403, .refusedStatus), (408, .transportError),
                         (429, .transportError), (503, .transportError)] {
    check(Fetcher.logoHeadRefusal(statusCode: code, mimeType: "image/png", expectedLength: 88) == expected,
          "logo HTTP \(code) is classified before a body is read")
}
check(Fetcher.logoHeadRefusal(statusCode: 200, mimeType: "text/html", expectedLength: 1) == .refusedType,
      "an HTML error page is not retried every foreground")
check(Fetcher.logoHeadRefusal(statusCode: 200, mimeType: "image/png", expectedLength: 1024 * 1024 + 1) == .refusedSize,
      "logos keep their independent one MiB cap")
check(Fetcher.logoHeadRefusal(statusCode: 200, mimeType: "image/webp", expectedLength: -1) == nil,
      "an unknown length uses the capped reader")

check(Fetcher.headRefusal(statusCode: 404, mimeType: "image/jpeg", expectedLength: 1000) == .refusedStatus,
      "a missing image is refused before its body is read")
check(Fetcher.headRefusal(statusCode: 302, mimeType: "image/jpeg", expectedLength: 0) == .refusedStatus,
      "a redirect that was not followed is refused for its status")
check(Fetcher.headRefusal(statusCode: 200, mimeType: "text/html", expectedLength: 1000) == .refusedType,
      "a page that is not an image is refused before its body is read")
check(Fetcher.headRefusal(statusCode: 200, mimeType: nil, expectedLength: 1000) == .refusedType,
      "a response with no type is refused")
check(Fetcher.headRefusal(statusCode: 200, mimeType: "image/jpeg",
                          expectedLength: Int64(Fetcher.maxSourceBytes) + 1) == .refusedSize,
      "a declared length over the cap is refused before its body is read")
check(Fetcher.headRefusal(statusCode: 200, mimeType: "image/jpeg", expectedLength: -1) == nil,
      "an image of unknown length is read, under the cap")
check(Fetcher.headRefusal(statusCode: 200, mimeType: "IMAGE/PNG",
                          expectedLength: Int64(Fetcher.maxSourceBytes)) == nil,
      "an image of exactly the cap is read")

// MARK: A whole response

section("a whole response")
func examined(_ body: Data?, status: Int = 200, type: String? = "image/png") -> (end: End, jpeg: Data?) {
    Fetcher.examine(statusCode: status, mimeType: type, body: body ?? Data(), maxPixelWidth: Fetcher.maxPixelWidth)
}
let accepted = examined(landscape)
check(accepted.end == .accepted && isJPEG(accepted.jpeg), "a generated 1920 by 1080 PNG is accepted and comes back as JPEG")
check(inspect(accepted.jpeg).map { $0.width <= Fetcher.maxPixelWidth } == true,
      "the accepted JPEG is no wider than 3840")
let acceptedLarge = examined(large)
check(acceptedLarge.end == .accepted && inspect(acceptedLarge.jpeg)?.width == 3840,
      "a 4000 by 2250 image is accepted and comes back 3840 wide")
check(acceptedLarge.jpeg.map { $0.count <= TopShelfSnapshot.maxWideArtworkBytes } == true,
      "the accepted JPEG fits the stored-image cap that the commit checks")
let acceptedForHD = large.map { (body: Data) -> (end: End, jpeg: Data?) in
    Fetcher.examine(statusCode: 200, mimeType: "image/png", body: body,
                    maxPixelWidth: Fetcher.storedPixelWidth(forDisplayWidth: 1920))
}
check(acceptedForHD?.end == .accepted && same(size(acceptedForHD?.jpeg), 1920, 1080),
      "for a 1080p Apple TV a 4000 by 2250 image is accepted and comes back 1920 by 1080")
check(landscape.map { Fetcher.examine(statusCode: 200, mimeType: "image/png", body: $0, maxPixelWidth: 0).end } == .refusedType,
      "a width bound of zero stores nothing")
let refusedPoster = examined(poster)
check(refusedPoster.end == .refusedShape && refusedPoster.jpeg == nil, "a 600 by 900 image is refused for its shape")
check(examined(narrow).end == .refusedShape, "a 1000 by 562 image is refused as too small")
let refusedTurned = examined(turnedToPortrait, type: "image/jpeg")
check(refusedTurned.end == .refusedShape && refusedTurned.jpeg == nil,
      "an image whose stored pixels are landscape but whose orientation makes it portrait is refused")
check(examined(turnedToLandscape, type: "image/jpeg").end == .accepted,
      "an image whose stored pixels are portrait but whose orientation makes it landscape is accepted")
let refusedPage = examined(notAnImage, type: "image/jpeg")
check(refusedPage.end == .refusedType && refusedPage.jpeg == nil,
      "bytes that are not an image are refused for their type, whatever the header says")
check(examined(tiff, type: "image/tiff").end == .refusedType, "a type the fetcher does not decode is refused")
check(examined(landscape, type: "text/plain").end == .refusedType, "an image sent as text is refused for its type")
check(examined(landscape, status: 404).end == .refusedStatus, "an image sent with a failure status is refused")
check(examined(Data(count: Fetcher.maxSourceBytes + 1), type: "image/jpeg").end == .refusedSize,
      "a body over the cap is refused for its size before it is decoded")
check(examined(Data()).end == .refusedType, "an empty body is refused")
let huge = image(5600, 3150)
check(huge != nil && same(size(huge), 5600, 3150), "a 5600 by 3150 image is drawn and its header read")
check(huge.map { Fetcher.examine(statusCode: 200, mimeType: "image/png", body: $0, maxPixelWidth: Fetcher.maxPixelWidth).end
                     == .refusedShape } == true,
      "an image with more pixels than the decode bound is refused from its header")
check(huge.map { Fetcher.encodeJPEG($0, maxPixelWidth: Fetcher.maxPixelWidth) == nil } == true,
      "an image with more pixels than the decode bound is never decoded")
let ends: [End] = [accepted.end, refusedPoster.end, refusedTurned.end, refusedPage.end]
check(ends.map { TopShelfPlan.entersFailedList($0) } == [false, true, true, true],
      "a refusal of a whole response enters the failed list and an acceptance does not")

// MARK: A decode handed to the decode queue

section("a decode runs on the decode queue, is delivered once, and a cancellation ends it at once")
final class Delivered: @unchecked Sendable {
    private let lock = NSLock()
    private var ends: [End] = []
    func add(_ end: End) { lock.lock(); ends.append(end); lock.unlock() }
    var all: [End] { lock.lock(); defer { lock.unlock() }; return ends }
}
let running = Fetcher.DecodeTicket()
let firstDelivered = Delivered()
let firstDelivery: @Sendable (Fetcher.Examined) -> Void = { (result: Fetcher.Examined) -> Void in firstDelivered.add(result.end) }
check(running.start(firstDelivery) && !running.isCancelled, "a ticket that was not cancelled takes its delivery")
running.cancel()
running.finish((end: .accepted, jpeg: nil))
check(firstDelivered.all == [.cancelled] && running.isCancelled,
      "a cancellation is delivered at once, and a decode that finishes later delivers nothing")
let early = Fetcher.DecodeTicket()
early.cancel()
let secondDelivered = Delivered()
let secondDelivery: @Sendable (Fetcher.Examined) -> Void = { (result: Fetcher.Examined) -> Void in secondDelivered.add(result.end) }
check(!early.start(secondDelivery) && secondDelivered.all == [.cancelled],
      "a ticket cancelled before its decode starts delivers the cancellation and decodes nothing")
let finished = Fetcher.DecodeTicket()
let thirdDelivered = Delivered()
let thirdDelivery: @Sendable (Fetcher.Examined) -> Void = { (result: Fetcher.Examined) -> Void in thirdDelivered.add(result.end) }
_ = finished.start(thirdDelivery)
finished.finish((end: .accepted, jpeg: nil))
finished.cancel()
check(thirdDelivered.all == [.accepted], "a finished decode is delivered once, and a later cancellation adds nothing")
let stopped = Fetcher.DecodeTicket()
stopped.cancel()
let skipped = landscape.map { (body: Data) -> (end: End, jpeg: Data?) in
    Fetcher.examine(statusCode: 200, mimeType: "image/png", body: body, maxPixelWidth: Fetcher.maxPixelWidth,
                    ticket: stopped)
}
check(skipped?.end == .cancelled && skipped?.jpeg == nil, "a decode whose ticket is cancelled decodes and encodes nothing")
check(landscape.map { Fetcher.encodeJPEG($0, maxPixelWidth: Fetcher.maxPixelWidth, ticket: stopped) == nil } == true,
      "an encode whose ticket is cancelled stops before the JPEG")
let offPool = Delivered()
let offPoolDone = DispatchSemaphore(value: 0)
let offPoolBody = landscape ?? Data()
Task.detached { () async -> Void in
    let result = await Fetcher.examineOffPool(statusCode: 200, mimeType: "image/png", body: offPoolBody,
                                              maxPixelWidth: Fetcher.maxPixelWidth)
    offPool.add(result.end)
    offPoolDone.signal()
}
offPoolDone.wait()
check(offPool.all == [.accepted], "a decode handed to the decode queue comes back with the same decision")
let cancelledFirst = Delivered()
let cancelledDone = DispatchSemaphore(value: 0)
let cancelledTask = Task.detached { () async -> Void in
    while !Task.isCancelled { await Task.yield() }
    let result = await Fetcher.examineOffPool(statusCode: 200, mimeType: "image/png", body: offPoolBody,
                                              maxPixelWidth: Fetcher.maxPixelWidth)
    cancelledFirst.add(result.end)
    cancelledDone.signal()
}
cancelledTask.cancel()
cancelledDone.wait()
check(cancelledFirst.all == [.cancelled], "a task cancelled before its decode gets the cancellation, not a decision")

section("local title fallback uses the safe backdrop and one temporary JPEG")
final class Widths: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []
    var all: [Int] { lock.lock(); defer { lock.unlock() }; return values }
    func add(_ value: Int) { lock.lock(); defer { lock.unlock() }; values.append(value) }
}
let sourceWidths = Widths()
func render(_ text: String, _ source: URL, _ temporary: URL, cancelled: Bool = false) -> End? {
    let delivered = Delivered()
    let done = DispatchSemaphore(value: 0)
    let task = Task.detached {
        if cancelled { while !Task.isCancelled { await Task.yield() } }
        delivered.add(await Fetcher.renderTitle(text, over: source, to: temporary, maxPixelWidth: 1280,
                                                  measured: { sourceWidths.add($0) }))
        done.signal()
    }
    if cancelled { task.cancel() }
    done.wait()
    return delivered.all.first
}
do {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("plain.jpg"), output = folder.appendingPathComponent("temporary.jpg")
    let link = folder.appendingPathComponent("alias.jpg")
    let bright = field(1920, 1080, gray: 0.8) ?? Data()
    try bright.write(to: source)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
    check(render("Ignored", link, output) == .transportError && render("Ignored", source, output, cancelled: true) == .cancelled
            && !FileManager.default.fileExists(atPath: output.path), "a link or cancelled request writes nothing")
    for empty in ["  \n\t", "\u{200B}\u{200D}\u{FEFF}"] {
        check(render(empty, source, output) == .refusedType && !FileManager.default.fileExists(atPath: output.path),
              "an invisible title never produces a branded JPEG")
    }
    for title in ["Orbit", "Agua\u{0301}  🪐", "👨‍👩‍👧‍👧", "مُغَامَرَاتٌ في المَدِينَةِ 2049", "夜明けの 星たち",
                  "A\u{309}\u{30A}\u{308}\u{327}\u{303}gil", String(repeating: "Wide horizon ", count: 32),
                  String(repeating: "W", count: 160)] {
        let end = render(title, source, output)
        let data = try? Data(contentsOf: output)
        let mark = ink(data)
        check(end == .accepted && isJPEG(data) && same(size(data), 1280, 720)
                && mark.minX >= 25 && mark.maxX < 239 && mark.minY >= 53 && mark.maxY <= 132
                && mark.height >= 12 && mark.width >= 12,
              "visible, unclipped title ink stays above the app row at the requested resolution")
        if data != nil { try FileManager.default.removeItem(at: output) }
    }
    check((try? Data(contentsOf: source)) == bright, "local decoration never modifies the original backdrop")
    check(!sourceWidths.all.isEmpty && Set(sourceWidths.all) == [1920], "each picture reports the width of its source, not of its result")
    try turnedToPortrait?.write(to: source)
    check(render("Orbit", source, output) == .refusedShape && !FileManager.default.fileExists(atPath: output.path),
          "a sideways poster is refused before drawing")
    try turnedToLandscape?.write(to: source)
    check(render("Orbit", source, output) == .accepted
            && inspect(try? Data(contentsOf: output)).map { $0.width == 1280 && $0.height == 720 && $0.orientation == 1 } == true,
          "the title is drawn after normalising the stored image orientation")
} catch {
    check(false, "local decoration fixture: \(error)")
}

// MARK: The session

section("the session")
let configuration = Fetcher.session.configuration
check(configuration.httpShouldSetCookies == false && configuration.httpCookieAcceptPolicy == .never
          && configuration.httpCookieStorage == nil,
      "the session sends and keeps no cookies")
check(configuration.urlCache == nil && configuration.requestCachePolicy == .reloadIgnoringLocalCacheData,
      "the session has no cache")
check(configuration.httpMaximumConnectionsPerHost == 1, "the session opens one connection per host")
check(configuration.timeoutIntervalForRequest == 8 && configuration.timeoutIntervalForResource == 10,
      "the session gives a request 8 seconds and a whole fetch 10")
check(configuration.waitsForConnectivity == false, "the session does not wait for a network to appear")
check(Fetcher.session.delegate is Fetcher.RedirectDelegate, "the session admits redirects through the fetcher's delegate")

// MARK: Redirects

section("redirects")
/// What one call of the delegate handed back. The delegate answers in the call itself.
final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?
    private var answered = false

    func set(_ value: URLRequest?) {
        lock.lock()
        defer { lock.unlock() }
        request = value
        answered = true
    }

    var followed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return answered && request != nil
    }

    var refused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return answered && request == nil
    }
}

let tasks = URLSession(configuration: .ephemeral)
let delegate = Fetcher.RedirectDelegate()
let start = URL(string: "https://art.invalid/backdrop") ?? URL(fileURLWithPath: "/")
func hop(_ task: URLSessionTask, to address: String) -> Answer {
    // An answer that is never set is neither followed nor refused, so a fixture that cannot be built fails.
    let answer = Answer()
    guard let response = HTTPURLResponse(url: start, statusCode: 302, httpVersion: "HTTP/1.1",
                                         headerFields: ["Location": address]) else { return answer }
    let next = URL(string: address) ?? start
    delegate.urlSession(tasks, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: next),
                        completionHandler: { (request: URLRequest?) -> Void in answer.set(request) })
    return answer
}
// Created and never resumed: a task that is not started makes no request.
let first = tasks.dataTask(with: start)
let second = tasks.dataTask(with: start)
let third = tasks.dataTask(with: start)
check(first.state == .suspended && second.state == .suspended && third.state == .suspended,
      "the tasks handed to the delegate were never started")
check(hop(first, to: "http://art.invalid/backdrop").refused, "an http hop is refused")
check(hop(first, to: "https:///backdrop").refused, "a hop with no host is refused")
check(hop(first, to: "ftp://art.invalid/backdrop").refused, "a hop to another scheme is refused")
let admitted = (1...3).map { (index: Int) -> Bool in hop(first, to: "https://art\(index).invalid/backdrop").followed }
check(admitted == [true, true, true], "three https hops are followed, the refused hops having used none of them")
check(hop(first, to: "https://art4.invalid/backdrop").refused, "a fourth hop is refused")
check(hop(second, to: "https://art.invalid/other").followed, "another task has hops of its own")
let fourth = (1...4).map { (index: Int) -> Bool in hop(third, to: "https://art\(index).invalid/backdrop").followed }
check(fourth == [true, true, true, false], "a task with no refused hop is still cut at its fourth")
delegate.urlSession(tasks, task: third, didCompleteWithError: nil)
check(hop(third, to: "https://art.invalid/again").followed, "a finished task's count is forgotten")
tasks.invalidateAndCancel()

// MARK: Result

print("\n\(checks - failures)/\(checks) checks passed")
if failures > 0 {
    print("FAILED: \(failures)")
    exit(1)
}
print("OK")

    }
}
