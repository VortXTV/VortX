import Foundation
import AppKit

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }
enum VXProbe { static func log(_ channel: String, _ message: String) {} }

/// Replace transport only. The real image loader still runs its gates, decoded caches and ImageIO.
final class URLSession: Sendable {
    actor Requests {
        var scoped: [Bool] = []
        var failNext = false
        func record(_ scopedRequest: Bool) -> Int {
            scoped.append(scopedRequest)
            defer { failNext = false }
            return failNext ? 404 : 200
        }
        func fail() { failNext = true }
    }
    static let requests = Requests()
    private let isolated: Bool

    init(configuration: URLSessionConfiguration) {
        isolated = configuration.urlCache == nil && configuration.httpCookieStorage == nil
            && configuration.urlCredentialStorage == nil && configuration.requestCachePolicy == .reloadIgnoringLocalCacheData
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        precondition(request.cachePolicy == (isolated ? .reloadIgnoringLocalCacheData : .returnCacheDataElseLoad))
        precondition(request.url?.absoluteString == "https://provider.invalid/current.png")
        let status = await Self.requests.record(isolated)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        return (bitmap.representation(using: .png, properties: [:])!,
                HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@main enum TVBackdropImageCacheTests {
    static func main() async {
        let address = "https://provider.invalid/current.png"
        let first = UUID(), second = UUID()
        for size: CGFloat in [1280, 3840] {
            let card = await PosterImageLoader.load(address, maxPixel: size)
            let a = await PosterImageLoader.load(address, maxPixel: size, grant: first)
            let sameA = await PosterImageLoader.load(address, maxPixel: size, grant: first)
            let b = await PosterImageLoader.load(address, maxPixel: size, grant: second)
            let again = await PosterImageLoader.load(address, maxPixel: size)
            precondition(card != nil && a != nil && b != nil && a === sameA && card !== a && a !== b)
            if size == 1280 { precondition(card === again) }
        }
        let seen = await URLSession.requests.scoped
        // Standard LRU can keep all three. The UHD budget is two images, so the card reloads.
        precondition(seen == [false, true, true, false, true, true, false])
        await URLSession.requests.fail()
        let miss = await PosterImageLoader.load(address, maxPixel: 1920, grant: first)
        let repeatedMiss = await PosterImageLoader.load(address, maxPixel: 1920, grant: first)
        let independent = await PosterImageLoader.load(address, maxPixel: 1920, grant: second)
        let total = await URLSession.requests.scoped.count
        precondition(miss == nil && repeatedMiss == nil && independent != nil && total == seen.count + 2)
        print("PASS grant-specific image bytes, decoded hits, failure suppression and default poster behavior")
    }
}
