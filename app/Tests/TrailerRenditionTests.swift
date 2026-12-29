// Compiled beside the resolver so the fixture can exercise its private selection and cache.
import Foundation

enum TMDBClient { static let preferredTrailerLanguages = ["en"] }

extension YouTubeDirectResolver {
    static func testDelivery() throws {
        let master = "https://manifest.googlevideo.com/api/manifest/hls_variant/key/main.m3u8"
        let combined = "https://m.googlevideo.com/combined"
        let split = "https://m.googlevideo.com/split"
        let voice = "https://m.googlevideo.com/audio"
        func select(_ manifest: String?, muxed: Bool = false, splitPair: Bool = true,
                    muxedOnly: Bool = false, dub: Bool = false) throws -> Resolved? {
            var source: [String: Any] = [:]
            if let manifest { source["hlsManifestUrl"] = manifest }
            if muxed { source["formats"] = [["itag": 22, "url": combined]] }
            if splitPair {
                var tracks: [[String: Any]] = [
                    ["url": split, "height": 1080, "mimeType": "video/mp4; codecs=avc1"],
                    ["url": voice, "mimeType": "audio/mp4", "audioTrack": ["id": "en.4", "audioIsDefault": true]]
                ]
                if dub { tracks.append(["url": voice + "2", "mimeType": "audio/mp4", "audioTrack": ["id": "fr.1"]]) }
                source["adaptiveFormats"] = tracks
            }
            let data = try JSONSerialization.data(withJSONObject: source)
            let streaming = try JSONDecoder().decode(PlayerResponse.StreamingData.self, from: data)
            return delivery(from: streaming, maxHeight: 1080, wantMuxedOnly: muxedOnly,
                            preferredLanguages: ["fr"], userAgent: "test-client")
        }
        let segmented = try select(master)
        precondition(segmented?.isManifest == true && segmented?.audioURL == nil)
        precondition(segmented?.videoURL.absoluteString == master && segmented?.alternate == nil)
        let only = try select(master, splitPair: false)
        precondition(only?.videoURL == segmented?.videoURL)
        let movie = try select(master, muxed: true)!
        precondition(movie.videoURL.absoluteString == combined && movie.isMuxed)
        precondition(movie.alternate?.absoluteString == master)
        uaRegistry.record(movie)
        precondition(alternateRendition(for: movie.videoURL) == movie.alternate)
        precondition(requiredUserAgent(for: movie.alternate!) == "test-client")
        precondition(alternateRendition(for: movie.alternate!) == nil)
        precondition(alternateRendition(for: URL(string: combined + "2")!) == nil)
        let localized = try select(master, muxed: true, dub: true)
        precondition(localized?.audioURL?.absoluteString == voice + "2" && localized?.alternate == movie.alternate)
        let muxOnly = try select(master, muxedOnly: true)
        precondition(muxOnly == nil)
        let original = try select(nil)
        precondition(original?.videoURL.absoluteString == split && original?.audioURL?.absoluteString == voice)
        for rejected in ["http://m.googlevideo.com/x.m3u8", "https://m.googlevideo.com.invalid/x.m3u8",
                         "https://user@m.googlevideo.com/x.m3u8", "https://m.googlevideo.com/x.mp4",
                         "https://m.googlevideo.com:777/x.m3u8", "file:///x.m3u8"] {
            let result = try select(rejected, splitPair: false)
            precondition(result == nil)
        }
        print("Trailer master, combined and split tracks, language selection and bound fallback passed")
    }
}

@main enum TrailerRenditionTests {
    static func main() throws { try YouTubeDirectResolver.testDelivery() }
}
