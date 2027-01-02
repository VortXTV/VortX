import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// Downloads one wide image for the Apple TV Top Shelf spotlight, checks it, and writes it as a JPEG to the
/// temporary file the writer names, for the writer to commit.
///
/// A download came over https through at most three secure redirects. Its 2xx response was an image of at
/// most `maxSourceBytes`; its pixel size, read from the image header with
/// the orientation applied, passed the plan's rule for wide art (`TopShelfPlan.wideFetchEnd`); and the file
/// holds one fresh JPEG encode, no wider than `maxPixelWidth`, with no orientation left to apply, that fits the
/// stored-image cap `commitWideArtwork` checks. The system therefore never decodes a downloaded byte itself.
///
/// It holds no state but one cookie-free session and one serial decode queue, has no main-actor state and imports
/// no user interface framework. Every decode and encode runs on that queue, one image at a time, never on the
/// task's own thread. It writes only the temporary file it is given and never renames, commits or removes
/// anything: the wide folder, the ownership checks and the commit all belong to the writer.
enum TopShelfWideArtFetcher {

    /// The most bytes read from one response: the plan's cap, so the fetcher and the rule cannot disagree.
    static let maxSourceBytes = TopShelfPlan.maxWideSourceBytes

    /// The widest stored image, in pixels: the Top Shelf of an Apple TV showing 4K.
    static let maxPixelWidth = 3840

    /// The narrowest bound a stored image is encoded at: the Top Shelf of an Apple TV showing 1080p.
    static let minStoredPixelWidth = 1920

    /// The width a stored image is encoded at for a display `displayWidth` pixels wide: that width, kept between
    /// `minStoredPixelWidth` and `maxPixelWidth`. An Apple TV showing 1080p therefore never decodes, encodes or
    /// stores a 4K image it cannot show, and an unknown width is treated as the smallest Apple TV.
    static func storedPixelWidth(forDisplayWidth displayWidth: Int) -> Int {
        min(maxPixelWidth, max(minStoredPixelWidth, displayWidth))
    }

    /// The most pixels a downloaded image may have before it is decoded, the bound the app already applies to
    /// other artwork it decodes. A small body can declare a huge image, so this is checked from the header,
    /// before anything is decoded. A 4K backdrop is well inside it.
    static let maxSourcePixels = 16_777_216

    /// The image types decoded at all. A body is handed to ImageIO only when its first bytes are those of one of
    /// these types (`hasDecodableSignature`), and the type ImageIO then reports must be one of them too, checked
    /// before anything else it reads, the number of frames included.
    private static let decodableTypes: Set<String> = [
        "public.jpeg", "public.png", "org.webmproject.webp", "public.heic", "public.heif",
    ]

    private static let jpegSignature: [UInt8] = [0xFF, 0xD8, 0xFF]
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let riffTag = Array("RIFF".utf8)
    private static let webpTag = Array("WEBP".utf8)
    private static let fileTypeTag = Array("ftyp".utf8)
    /// The major brands of a HEIF still image or image sequence, read at bytes 8 to 11 after `ftyp`.
    private static let heifBrands: Set<[UInt8]> = Set(["heic", "heix", "mif1", "msf1", "heim", "heis", "hevc"].map {
        (brand: String) -> [UInt8] in Array(brand.utf8)
    })

    /// Whether the first bytes of `data` are those of a JPEG, a PNG, a WebP or a HEIF image. Nothing else is
    /// handed to ImageIO, so a GIF of thousands of frames or another container is refused without being parsed.
    static func hasDecodableSignature(_ data: Data) -> Bool {
        let head = [UInt8](data.prefix(12))
        func has(_ tag: [UInt8], at offset: Int) -> Bool {
            head.count >= offset + tag.count && Array(head[offset..<(offset + tag.count)]) == tag
        }
        if has(jpegSignature, at: 0) || has(pngSignature, at: 0) { return true }
        if has(riffTag, at: 0) && has(webpTag, at: 8) { return true }
        return has(fileTypeTag, at: 4) && head.count >= 12 && heifBrands.contains(Array(head[8..<12]))
    }

    private static let jpegType = "public.jpeg"
    private static let jpegQuality = 0.85

    /// EXIF orientations 5 to 8 turn the stored pixels a quarter turn, so the image as shown has its width
    /// and height swapped.
    private static let quarterTurnOrientations: ClosedRange<Int> = 5...8

    /// How many body bytes are read between two looks at cancellation.
    private static let cancellationStride = 64 * 1024

    /// How one whole response ends, and the JPEG to store when it is accepted.
    typealias Examined = (end: TopShelfPlan.WideFetchEnd, jpeg: Data?)

    /// The one queue every decode and encode runs on. It is serial, so the pass and the playback prefetch never
    /// hold two decoded images at once, and it is not the cooperative pool, whose few threads an image decode
    /// would hold for as long as it runs.
    private static let decodeQueue = DispatchQueue(label: "vortx.topShelf.wideDecode", qos: .utility)

    /// One decode handed to `decodeQueue`, delivered once: by its decision, or at once by the task's cancellation,
    /// whichever comes first. A cancelled ticket also tells the decode to stop at its next look. Its state is
    /// guarded by its own lock, so the queue and the cancelling task may use it at the same time.
    final class DecodeTicket: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var delivery: (@Sendable (Examined) -> Void)?

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        /// Gives the ticket the one place its result goes. False when it was cancelled first: the cancellation
        /// is delivered there at once and nothing is to be decoded.
        func start(_ deliver: @escaping @Sendable (Examined) -> Void) -> Bool {
            lock.lock()
            guard !cancelled else {
                lock.unlock()
                deliver((end: .cancelled, jpeg: nil))
                return false
            }
            delivery = deliver
            lock.unlock()
            return true
        }

        /// The task was cancelled: the waiting task gets `cancelled` now, and the decode stops at its next look.
        func cancel() {
            lock.lock()
            cancelled = true
            let pending = delivery
            delivery = nil
            lock.unlock()
            pending?((end: .cancelled, jpeg: nil))
        }

        /// The decode decided. Delivered only when nothing was delivered before.
        func finish(_ result: Examined) {
            lock.lock()
            let pending = delivery
            delivery = nil
            lock.unlock()
            pending?(result)
        }
    }

    /// Admits a redirect only when the next hop is https with a host and `TraktArtworkPolicy.RedirectBudget`
    /// still admits a hop for the task. A refused hop is not counted against the budget. A refused redirect
    /// ends the request with the redirect response itself, which is then refused for its status. Its one stored
    /// value is the budget, which guards its own counts with a lock, so the session may call it on any queue.
    final class RedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let redirects = TraktArtworkPolicy.RedirectBudget()

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let url = request.url, TopShelfWideArtFetcher.isSecure(url),
                  redirects.admit(taskID: task.taskIdentifier) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            redirects.finish(taskID: task.taskIdentifier)
        }
    }

    /// The one session every wide image is asked through: ephemeral, no cookies and no cache, so a request
    /// carries nothing about the viewer and leaves nothing behind; one connection per host; 8 seconds for a
    /// request and 10 for a whole fetch, so one slow host cannot hold a pass.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 10
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: RedirectDelegate(), delegateQueue: nil)
    }()

    /// Whether an address may be asked at all: https, with a host.
    private static func isSecure(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
    }

    // MARK: Image header and re-encode

    /// An image source over `data` when it is one this fetcher decodes, with its pixel size as shown, read
    /// from the header alone. Nothing is decoded here.
    private static func inspected(_ data: Data) -> (source: CGImageSource, width: Int, height: Int)? {
        let options = [kCGImageSourceShouldCache: false] as [CFString: Any] as CFDictionary
        guard !data.isEmpty, data.count <= maxSourceBytes, hasDecodableSignature(data),
              let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String?, decodableTypes.contains(type),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        if quarterTurnOrientations.contains(orientation) { return (source, height, width) }
        return (source, width, height)
    }

    /// The pixel size of an image as it is shown, read from its header with the orientation applied, so
    /// landscape pixels tagged to show as portrait read as portrait. Nil for bytes that are not an image this
    /// fetcher decodes.
    static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let image = inspected(data) else { return nil }
        return (image.width, image.height)
    }

    /// The app rail occupies the lower part of the screen. Core Graphics measures from the bottom.
    static func logoFrame(backdrop: CGSize, logo: CGSize) -> CGRect {
        guard logo.width > 0, logo.height > 0, backdrop.width > 0, backdrop.height > 0 else { return .zero }
        let scale = min(backdrop.width * 0.30 / logo.width, backdrop.height * 0.145 / logo.height)
        return CGRect(x: backdrop.width * 0.06, y: backdrop.height * 0.52,
                      width: logo.width * scale, height: logo.height * scale)
    }

    private static let maxLogoBytes = 1024 * 1024

    /// Keep the source limits independent of the backdrop. Reject opaque placeholders and marks
    /// with no usable ink, then fit the visible logo rather than the surrounding transparent canvas.
    private static func clearLogo(_ data: Data, ticket: DecodeTicket?) -> CGImage? {
        guard data.count <= maxLogoBytes, let source = inspected(data),
              source.width >= 64, source.height >= 16, source.width > source.height,
              source.width <= 4_194_304 / source.height else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(1200, source.width),
        ] as [CFString: Any] as CFDictionary
        guard let logo = CGImageSourceCreateThumbnailAtIndex(source.source, 0, options),
              let sample = CGContext(data: nil, width: logo.width, height: logo.height, bitsPerComponent: 8,
                                     bytesPerRow: logo.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                         CGImageAlphaInfo.premultipliedLast.rawValue),
              let rgba = sample.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: logo.width, height: logo.height)
        sample.draw(logo, in: bounds)
        var left = logo.width, right = 0, top = logo.height, bottom = 0
        var clear = 0, solid = 0, dark = 0
        for y in 0..<logo.height {
            if y % 64 == 0 && ticket?.isCancelled == true { return nil }
            for x in 0..<logo.width {
                let i = (y * logo.width + x) * 4
                let alpha = rgba[i + 3]
                if alpha < 32 { clear += 1; continue }
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = max(bottom, y)
                if alpha > 128 {
                    solid += 1
                    if max(rgba[i], rgba[i + 1], rgba[i + 2]) < alpha / 3 { dark += 1 }
                }
            }
        }
        guard clear >= logo.width * logo.height / 100, solid >= 32, right - left >= 15, bottom - top >= 5 else {
            return nil
        }
        // A nearly black monochrome wordmark needs its light variant against the dark scrim.
        if dark * 10 >= solid * 9 {
            sample.setBlendMode(.sourceAtop)
            sample.setFillColor(gray: 1, alpha: 1)
            sample.fill(bounds)
        }
        return sample.makeImage()?.cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1))
    }

    /// Shape the entire paragraph together, so fallback fonts, joined emoji and bidirectional runs
    /// survive wrapping. Fit actual ink (including accents and descenders) to the space above the rail.
    private static func drawTitle(_ title: String, in rect: CGRect, context: CGContext) -> Bool {
        let bounded = String(title.unicodeScalars.prefix(TopShelfSnapshot.maxOverflowTitleScalars))
        let text = bounded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let size = rect.height * 0.55
        guard !text.isEmpty, let system = CTFontCreateUIFontForLanguage(.system, size, nil) else { return false }
        let traits = [kCTFontWeightTrait: 0.3] as CFDictionary
        let semibold = CTFontDescriptorCreateWithAttributes([kCTFontTraitsAttribute: traits] as CFDictionary)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateCopyWithAttributes(system, size, nil, semibold),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ]
        let paragraph = NSAttributedString(string: text, attributes: attributes)
        let typesetter = CTTypesetterCreateWithAttributedString(paragraph)
        let whole = CTTypesetterCreateLine(typesetter, CFRange(location: 0, length: paragraph.length))
        let advance = CTLineGetTypographicBounds(whole, nil, nil, nil)
        let rtl = CTLineGetOffsetForStringIndex(whole, 0, nil) > CTLineGetOffsetForStringIndex(whole, paragraph.length, nil)
        let limit = rect.width * 2.5
        for count in 1...3 {
            // Prefer a single line. Longer titles wrap near even widths before shrinking further.
            let measure = min(limit, max(rect.width, advance / CGFloat(count) * 1.15))
            var lines: [(line: CTLine, ink: CGRect)] = []
            var start = 0
            while start < paragraph.length && lines.count < count {
                let last = lines.count == count - 1
                let length = last ? paragraph.length - start : CTTypesetterSuggestLineBreak(typesetter, start, measure)
                guard length > 0 else { return false }
                var line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: length))
                if last && count == 3 && CTLineGetTypographicBounds(line, nil, nil, nil) > limit {
                    let dots = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
                    guard let cut = CTLineCreateTruncatedLine(line, limit, .end, dots) else { return false }
                    line = cut
                }
                let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                guard !ink.isEmpty else { return false }
                lines.append((line, ink))
                start += length
            }
            let gap = size * 0.13
            let height = lines.reduce(-gap) { $0 + $1.ink.height + gap }
            let width = lines.map(\.ink.width).max() ?? 0
            let scale = min(1, rect.width / width, rect.height / height)
            if (count == 1 && scale < 0.68) || (count == 2 && scale < 0.51) { continue }
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: scale, y: scale)
            context.textMatrix = .identity
            var y = height
            for (line, ink) in lines {
                let x = rtl ? width - ink.width : 0
                context.textPosition = CGPoint(x: x - ink.minX, y: y - ink.maxY)
                CTLineDraw(line, context)
                y -= ink.height + gap
            }
            return true
        }
        return false
    }

    private static func brandedImage(_ backdrop: CGImage, logo: Data?, title: String?, ticket: DecodeTicket?) -> CGImage? {
        let mark = logo.flatMap { clearLogo($0, ticket: ticket) }
        guard ticket?.isCancelled != true, mark != nil || (logo == nil && title != nil),
              let context = CGContext(data: nil, width: backdrop.width, height: backdrop.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: backdrop.width, height: backdrop.height)
        context.draw(backdrop, in: bounds)
        let shades = [CGColor(gray: 0, alpha: 0.61), CGColor(gray: 0, alpha: 0.46), CGColor(gray: 0, alpha: 0)]
        if let shade = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: shades as CFArray,
                                  locations: [0, 0.55, 1]) {
            context.drawLinearGradient(shade, start: .zero, end: CGPoint(x: bounds.width * 0.7, y: 0), options: [])
        }
        context.interpolationQuality = .high
        context.setShadow(offset: CGSize(width: 0, height: -bounds.height * 0.003),
                          blur: bounds.height * 0.009, color: CGColor(gray: 0, alpha: 0.85))
        if let mark {
            context.draw(mark, in: logoFrame(backdrop: bounds.size, logo: CGSize(width: mark.width, height: mark.height)))
        } else {
            let rect = CGRect(x: bounds.width * 0.06, y: bounds.height * 0.52,
                              width: bounds.width * 0.39, height: bounds.height * 0.24)
            guard let title, drawTitle(title, in: rect, context: context) else { return nil }
        }
        return context.makeImage()
    }

    /// One ImageIO thumbnail of `data` with the orientation applied, encoded as JPEG, no wider than
    /// `maxPixelWidth` and never enlarged. Nil when `data` is not an image this fetcher decodes, has more pixels
    /// than `maxSourcePixels`, or cannot be encoded, and when `ticket` was cancelled by the time the thumbnail
    /// was made.
    static func encodeJPEG(_ data: Data, maxPixelWidth: Int, logo: Data? = nil, ticket: DecodeTicket? = nil,
                           title: String? = nil) -> Data? {
        guard maxPixelWidth > 0, let image = inspected(data),
              image.width <= maxSourcePixels / image.height else { return nil }
        // The bound applies to the longer side. Capping it at that side keeps a smaller image at its size,
        // and for a landscape image the longer side is the width.
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixelWidth, max(image.width, image.height)),
        ] as [CFString: Any] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(image.source, 0, options),
              thumbnail.width <= maxPixelWidth else { return nil }
        let output = NSMutableData()
        guard ticket?.isCancelled != true,
              let destination = CGImageDestinationCreateWithData(output as CFMutableData, jpegType as CFString, 1,
                                                                 nil) else { return nil }
        let properties = [kCGImageDestinationLossyCompressionQuality: jpegQuality] as [CFString: Any] as CFDictionary
        let artwork: CGImage
        if logo != nil || title != nil {
            guard let marked = brandedImage(thumbnail, logo: logo, title: title, ticket: ticket) else { return nil }
            artwork = marked
        } else {
            artwork = thumbnail
        }
        guard ticket?.isCancelled != true else { return nil }
        CGImageDestinationAddImage(destination, artwork, properties)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    // MARK: Deciding a response

    /// The refusal the head of a response already shows, or nil when its body is worth reading.
    ///
    /// The plan's rule is asked with the declared length and the shape of a 16:9 image of the minimum width.
    /// Its order is status, type, size, shape, so only the status, the type and a declared length over the
    /// cap can refuse here. An unknown length is read under the cap.
    static func headRefusal(statusCode: Int, mimeType: String?, expectedLength: Int64) -> TopShelfPlan.WideFetchEnd? {
        let declared = expectedLength > 0 ? Int(clamping: expectedLength) : 1
        let end = TopShelfPlan.wideFetchEnd(statusCode: statusCode, mimeType: mimeType, byteCount: declared,
                                            pixelWidth: TopShelfPlan.minWidePixelWidth,
                                            pixelHeight: TopShelfPlan.minWidePixelWidth * 9 / 16)
        return end == .accepted ? nil : end
    }

    /// How a response ends once its whole body has been read, and the JPEG to store when it is accepted, no wider
    /// than `maxPixelWidth` (and never wider than the type's own bound).
    ///
    /// The plan's rule decides from the status, the type, the byte count and the pixel size read from the
    /// header. A body that is not an image this fetcher decodes is refused for its type, an image with more
    /// pixels than `maxSourcePixels` for its shape, and a JPEG over `TopShelfSnapshot.maxWideArtworkBytes`
    /// for its size. The body is decoded only once all of that has passed. With a cancelled `ticket` it ends
    /// `cancelled`: before anything is read when it was cancelled first, or with no JPEG when it was cancelled
    /// while the image was decoded.
    static func examine(statusCode: Int, mimeType: String?, body: Data, maxPixelWidth: Int,
                        logo: Data? = nil, ticket: DecodeTicket? = nil, title: String? = nil) -> Examined {
        guard ticket?.isCancelled != true else { return (.cancelled, nil) }
        let size = pixelSize(of: body)
        let end = TopShelfPlan.wideFetchEnd(statusCode: statusCode, mimeType: mimeType, byteCount: body.count,
                                            pixelWidth: size?.width ?? 0, pixelHeight: size?.height ?? 0)
        // Status, type and size are judged before the shape, so a refusal other than the shape stands.
        guard end == .accepted || end == .refusedShape else { return (end, nil) }
        guard let size else { return (.refusedType, nil) }
        guard end == .accepted, size.width <= maxSourcePixels / size.height else { return (.refusedShape, nil) }
        guard let jpeg = encodeJPEG(body, maxPixelWidth: min(maxPixelWidth, Self.maxPixelWidth),
                                    logo: logo, ticket: ticket, title: title) else {
            return ticket?.isCancelled == true ? (.cancelled, nil) : (.refusedType, nil)
        }
        guard jpeg.count <= TopShelfSnapshot.maxWideArtworkBytes else { return (.refusedSize, nil) }
        return (.accepted, jpeg)
    }

    /// `examine` on `decodeQueue`, waited for without holding a thread of the cooperative pool. The task's
    /// cancellation ends the wait at once with `cancelled`, so a pass's time limit bounds the decode as it bounds
    /// the download; the decode then stops at its next look and its result is dropped.
    static func examineOffPool(statusCode: Int, mimeType: String?, body: Data, logo: Data? = nil,
                               maxPixelWidth: Int, title: String? = nil) async -> Examined {
        let ticket = DecodeTicket()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Examined, Never>) -> Void in
                let delivery: @Sendable (Examined) -> Void = { (result: Examined) -> Void in
                    continuation.resume(returning: result)
                }
                guard ticket.start(delivery) else { return }
                let work: @Sendable () -> Void = { () -> Void in
                    ticket.finish(examine(statusCode: statusCode, mimeType: mimeType, body: body,
                                          maxPixelWidth: maxPixelWidth, logo: logo, ticket: ticket, title: title))
                }
                decodeQueue.async(execute: work)
            }
        } onCancel: {
            ticket.cancel()
        }
    }

    /// How reading one body ended.
    enum BodyRead: Equatable, Sendable {
        /// The whole body, at most `maxSourceBytes`.
        case complete(Data)
        /// The body runs past `maxSourceBytes`; the rest is never read.
        case tooLarge
        /// The task was cancelled while the body was read.
        case cancelled
    }

    /// Reads `bytes` whole, at most `maxSourceBytes`, into one byte array turned into `Data` once at the end.
    /// Appending to `Data` one byte at a time costs several times as much for the same bytes. Leaving the sequence
    /// early ends the request, so a body that runs past the cap is never read whole. Cancellation is looked at
    /// every `cancellationStride` bytes.
    static func readBody<Bytes: AsyncSequence>(_ bytes: Bytes, expectedLength: Int64,
                                               limit: Int = maxSourceBytes) async throws -> BodyRead
        where Bytes.Element == UInt8 {
        let cap = max(0, min(limit, maxSourceBytes))
        var buffer: [UInt8] = []
        if expectedLength > 0 {
            buffer.reserveCapacity(Int(clamping: min(expectedLength, Int64(cap))))
        }
        for try await byte in bytes {
            guard buffer.count < cap else { return .tooLarge }
            if buffer.count % cancellationStride == 0, Task.isCancelled { return .cancelled }
            buffer.append(byte)
        }
        return .complete(Data(buffer))
    }

    // MARK: Fetching

    /// Only re-open a capped, regular JPEG. Even a replaced file in a shared group cannot make
    /// decoration follow a symlink or block on a named pipe.
    static func readBackdrop(_ file: URL) -> Data? {
        guard file.isFileURL else { return nil }
        let parent = open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        let fd = openat(parent, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        let limit = TopShelfSnapshot.maxWideArtworkBytes
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_size <= limit, let bytes = try? input.read(upToCount: limit + 1),
              bytes.count == info.st_size, bytes.starts(with: jpegSignature) else { return nil }
        return bytes
    }

    /// A missing, invalid or oversized logo uses the normal artwork cooldown. Only transient
    /// failures leave its slot eligible for an immediate retry.
    static func logoHeadRefusal(statusCode: Int, mimeType: String?, expectedLength: Int64) -> TopShelfPlan.WideFetchEnd? {
        if statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode) { return .transportError }
        guard statusCode == 200 else { return .refusedStatus }
        guard mimeType?.lowercased().hasPrefix("image/") == true else { return .refusedType }
        return expectedLength > Int64(maxLogoBytes) ? .refusedSize : nil
    }

    /// Decoration is optional. It never requests private URLs or invalidates a stored plain image.
    private static func fetchLogo(for address: String) async -> (end: TopShelfPlan.WideFetchEnd, data: Data?) {
        if Task.isCancelled { return (.cancelled, nil) }
        guard let logo = TopShelfSnapshot.spotlightLogoAddress(forBackdrop: address),
              let url = URL(string: logo) else { return (.refusedStatus, nil) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.5)
        request.httpShouldHandleCookies = false
        request.setValue("image/png, image/webp", forHTTPHeaderField: "Accept")
        do {
            let (bytes, logoResponse) = try await session.bytes(for: request)
            guard let reply = logoResponse as? HTTPURLResponse, let final = reply.url, isSecure(final) else {
                return (.refusedStatus, nil)
            }
            if let refusal = logoHeadRefusal(statusCode: reply.statusCode, mimeType: reply.mimeType,
                                             expectedLength: reply.expectedContentLength) {
                return (refusal, nil)
            }
            switch try await readBody(bytes, expectedLength: reply.expectedContentLength, limit: maxLogoBytes) {
            case let .complete(data): return (.accepted, data)
            case .tooLarge: return (.refusedSize, nil)
            case .cancelled: return (.cancelled, nil)
            }
        } catch {
            return (Task.isCancelled ? .cancelled : .transportError, nil)
        }
    }

    /// Ask `address` for its image and, when it is accepted, write the JPEG to `temporary`, no wider than
    /// `maxPixelWidth`: the width `storedPixelWidth(forDisplayWidth:)` gives for the display it will be shown on.
    ///
    /// Returns `accepted` only after the whole JPEG is in `temporary`. Every other end leaves `temporary` as
    /// it was. An address that is not https with a host is never asked and is refused for its status, as a
    /// redirect to one is. A request that fails or times out, or a temporary file that cannot be written,
    /// ends `transportError`; a cancelled task ends `cancelled`. Neither says anything about the image. The
    /// caller decides what a cancellation means for its pass, and whether a slot was reached at all.
    /// `measured` is told the pixel width of the source, read from its header, before anything is decoded.
    static func fetch(_ address: String, to temporary: URL, maxPixelWidth: Int,
                      measured: (@Sendable (Int) -> Void)? = nil) async -> TopShelfPlan.WideFetchEnd {
        if Task.isCancelled { return .cancelled }
        let status: Int
        let mime: String?
        let body: Data
        let logo: Data?
        if let base = TopShelfSnapshot.backdrop(forLogoVariant: address) {
            guard let file = TopShelfSnapshot.wideArtworkURL(for: base, in: temporary.deletingLastPathComponent()),
                  let bytes = readBackdrop(file), !Task.isCancelled else {
                return Task.isCancelled ? .cancelled : .transportError
            }
            let response = await fetchLogo(for: base)
            guard let mark = response.data else { return response.end }
            status = 200
            mime = "image/jpeg"
            body = bytes
            logo = mark
        } else {
            logo = nil
            guard let url = URL(string: address), isSecure(url) else { return .refusedStatus }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("image/*", forHTTPHeaderField: "Accept")
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let reply = response as? HTTPURLResponse, let final = reply.url, isSecure(final) else {
                    return .refusedStatus
                }
                if let refusal = headRefusal(statusCode: reply.statusCode, mimeType: reply.mimeType,
                                             expectedLength: reply.expectedContentLength) { return refusal }
                switch try await readBody(bytes, expectedLength: reply.expectedContentLength) {
                case .tooLarge: return .refusedSize
                case .cancelled: return .cancelled
                case let .complete(read): body = read
                }
                status = reply.statusCode
                mime = reply.mimeType
            } catch {
                return failedRequestEnd(error)
            }
        }
        if Task.isCancelled { return .cancelled }
        if let measured, let size = pixelSize(of: body) { measured(size.width) }
        let examined = await examineOffPool(statusCode: status, mimeType: mime, body: body, logo: logo,
                                            maxPixelWidth: maxPixelWidth)
        return write(examined, to: temporary)
    }

    /// Only the writer chooses the checked local backdrop and fresh temporary destination.
    /// A title never becomes a URL, a file name or a network request.
    static func renderTitle(_ title: String, over source: URL, to temporary: URL, maxPixelWidth: Int,
                            measured: (@Sendable (Int) -> Void)? = nil) async -> TopShelfPlan.WideFetchEnd {
        if Task.isCancelled { return .cancelled }
        guard temporary.isFileURL, source != temporary,
              source.deletingLastPathComponent() == temporary.deletingLastPathComponent(),
              let bytes = readBackdrop(source) else { return .transportError }
        if let measured, let size = pixelSize(of: bytes) { measured(size.width) }
        let rendered = await examineOffPool(statusCode: 200, mimeType: "image/jpeg", body: bytes,
                                            maxPixelWidth: maxPixelWidth, title: title)
        return write(rendered, to: temporary)
    }

    private static func write(_ examined: Examined, to temporary: URL) -> TopShelfPlan.WideFetchEnd {
        guard examined.end == .accepted else { return examined.end }
        guard let jpeg = examined.jpeg else { return .refusedType }
        if Task.isCancelled { return .cancelled }
        do {
            try jpeg.write(to: temporary, options: .atomic)
        } catch {
            return .transportError
        }
        return .accepted
    }

    /// How a request that threw ends: `cancelled` when the task was cancelled, otherwise `transportError`.
    private static func failedRequestEnd(_ error: Error) -> TopShelfPlan.WideFetchEnd {
        if Task.isCancelled || error is CancellationError { return .cancelled }
        if let failure = error as? URLError, failure.code == .cancelled { return .cancelled }
        return .transportError
    }
}
