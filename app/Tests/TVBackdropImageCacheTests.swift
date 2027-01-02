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
        precondition(request.url?.absoluteString.hasPrefix("https://provider.invalid/current.png") == true)
        let status = await Self.requests.record(isolated)
        // An address can name the size of its picture, as in current.png?600x900.
        let size = request.url?.query?.prefix { $0 != "&" }.split(separator: "x").compactMap { Int($0) } ?? [2, 2]
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size[0], pixelsHigh: size[1],
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        return (bitmap.representation(using: .png, properties: [:])!,
                HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// What a card of the TV app keeps between two runs of its image task. The runner adds the cards' own `load`.
@MainActor class ShownCard {
    struct Rendering {
        let posterPixels = 1280, landscapePixels = 1280, lightweight = false
        func readyForArtwork() async -> Bool { true }
    }
    struct Request: Equatable { let id: String?, type: String, posters: [String] }
    let rendering = Rendering()
    var poster: String?, logo: NSImage?, usedBackdrop = false, failed = false, shown: Request?, emptied = 0
    var image: NSImage? { didSet { if image == nil, oldValue != nil { emptied += 1 } } }
    var synchronousCache: NSImage? {
        poster.flatMap(URL.init(string:)).flatMap { PosterImageLoader.cached($0, maxPixel: CGFloat(rendering.posterPixels)) }
    }
    func fetch(_ raw: String?) async -> NSImage? {
        await PosterImageLoader.load(raw, maxPixel: CGFloat(rendering.landscapePixels))
    }
}
enum LandscapeBackdropCache {
    static func backdrop(id: String, type: String) async -> String? { id == "known" ? "https://provider.invalid/current.png" : nil }
    static func logo(id: String, type: String) async -> String? { nil }
}

struct NextEpisode { let artwork: URL? }

@main enum TVBackdropImageCacheTests {
    /// The prompt for the next episode only looks for a still. A player that opens leaves it, a memory warning does not.
    /// The runner adds the prompt's own look-up.
    @MainActor static func nextEpisodeStill() async {
        let still = "https://provider.invalid/current.png?1280x720", poster = "https://provider.invalid/current.png?1000x1500"
        let episode = NextEpisode(artwork: URL(string: still))
        _ = await PosterImageLoader.load(still, maxPixel: 600)
        _ = await PosterImageLoader.load(poster)
        precondition(promptStill(episode) != nil)
        // The viewer goes on through rows of small posters and logos before they resume.
        for tile in 0..<40 {
            _ = await PosterImageLoader.load("https://provider.invalid/current.png?342x513&tile=\(tile)")
        }
        for _ in 0..<100 where PosterImageLoader.cached(URL(string: poster)!) != nil {
            PosterImageLoader.releaseDecodedImages(reason: "test", keepingStills: true)
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(PosterImageLoader.cached(URL(string: poster)!) == nil, "a poster nothing shows stayed beside the player")
        precondition(promptStill(episode) != nil, "the prompt for the next episode lost its still")
        for _ in 0..<100 where promptStill(episode) != nil {
            PosterImageLoader.releaseDecodedImages(reason: "test")
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(promptStill(episode) == nil, "a memory warning kept a still")
        print("PASS the prompt for the next episode keeps its still when a player opens")
    }

    /// A memory warning, or a player that opens, while a poster and a wide card are on screen.
    @MainActor static func releaseWhileCardsAreVisible(_ address: String) async {
        let known = ShownCard.Request(id: "known", type: "movie", posters: [address])
        let poster = PosterCard(), wide = LandscapeCard()
        poster.poster = address
        await poster.load()
        await wide.load(known)
        let picture = poster.image, backdrop = wide.image
        precondition(picture != nil && backdrop != nil && wide.usedBackdrop)
        _ = await PosterImageLoader.load(address, maxPixel: 640)
        let asked = await URLSession.requests.scoped.count

        PosterImageLoader.releaseDecodedImages(reason: "test")
        await poster.load()
        await wide.load(known)
        let askedAfter = await URLSession.requests.scoped.count
        precondition(poster.image === picture && wide.image === backdrop && poster.emptied + wide.emptied == 0)
        precondition(askedAfter == asked, "a visible picture was fetched again")
        for _ in 0..<100 where PosterImageLoader.cached(URL(string: address)!, maxPixel: 640) != nil {
            PosterImageLoader.releaseDecodedImages(reason: "test")
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(PosterImageLoader.cached(URL(string: address)!, maxPixel: 640) == nil, "a picture nothing shows stayed")

        // A reused card never keeps the picture of another title.
        poster.poster = "https://provider.invalid/unknown.png"
        precondition(poster.synchronousCache == nil)
        await wide.load(.init(id: "unknown", type: "movie", posters: []))
        precondition(wide.image == nil && wide.failed && !wide.usedBackdrop)
        print("PASS cards on screen keep their pictures when the decoded caches are emptied")
    }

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
        await releaseWhileCardsAreVisible(address)
        await nextEpisodeStill()
    }
}
