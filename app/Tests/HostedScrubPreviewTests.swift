// Compile with -D TRICKPLAY_E2E_POLICY_TESTING, CommunityTrickplay.swift and HostedScrubPreview.swift.
// All responses are synthetic. Never reach a server or the viewer's settings.
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
enum HostedScrubPreviewTests {
    @MainActor static func main() async throws {
        let endpoint = "https://previews.example:8443"
        for invalid in ["", "http://previews.example", endpoint + "/foo", endpoint + "?q=123", endpoint + "#section",
                        "https://user@previews.example", "https://previews.example:0", "https://127.0.0.1",
                        "https://0x7f.0x0.0x0.0x1", "https://.example", "https://example.localhost", "https://fake%2eexample", endpoint + "\n",
                        "https://previews.example:65536", "https://previews.example\\@other.example"] {
            precondition(HostedScrubPreview.origin(invalid) == nil)
        }
        guard let origin = HostedScrubPreview.origin(endpoint + "/") else { fatalError("Expected HTTPS origin") }
        func make(_ id: String = "tt1234567", video: String = "tt1234567", type: String = "movie",
                  season: Int? = nil, episode: Int? = nil, duration: Double = 60) -> HostedScrubPreview? {
            HostedScrubPreview(origin: origin, type: type, id: id, video: video,
                               season: season, episode: episode, duration: duration)
        }
        guard let film = make(),
              let show = make(video: "tt1234567:1:2", type: "series", season: 1, episode: 2) else {
            fatalError("Expected movie and episode previews")
        }
        precondition(film.manifest.absoluteString == endpoint + "/movie/tt1234567.vtt")
        precondition(show.manifest.absoluteString == endpoint + "/series/tt1234567/1/2.vtt")
        precondition(show.sprite.absoluteString == endpoint + "/series/tt1234567/1/2.jpg")
        precondition(make("custom", video: "custom") == nil && make(type: "channel") == nil)
        precondition(make(video: "tt1234567:1:3", type: "series", season: 1, episode: 2) == nil)
        precondition(make(episode: 1) == nil && make(type: "series") == nil)
        precondition(make(duration: 0) == nil && make(duration: .nan) == nil && make(duration: .infinity) == nil)

        func accepts(_ status: Int, url: URL? = nil, headers: [String: String] = [:]) -> Bool {
            let fields = ["Content-Type": "text/vtt", "Content-Length": "24"].merging(headers) { _, new in new }
            let response = HTTPURLResponse(url: url ?? show.manifest, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: fields)!
            return HostedScrubPreview.responseBody(response, url: show.manifest, limit: 24) != nil
        }
        precondition(accepts(200) && !accepts(206) && !accepts(302) && !accepts(401))
        precondition(!accepts(200, url: film.manifest) && !accepts(200, url: URL(string: "https://other.example/2.vtt")))
        precondition(!accepts(200, headers: ["Content-Type": "image/jpeg"]))
        precondition(!accepts(200, headers: ["Content-Encoding": "gzip"]))
        precondition(!accepts(200, headers: ["Content-Length": "25"]))
        precondition(!accepts(200, headers: ["Content-Range": "bytes 0-23/24"]))

        let vtt = """
        WEBVTT

        00:00:00.000 --> 00:00:30.000
        2.jpg#xywh=0,0,160,90

        00:00:30.000 --> 00:01:00.000
        2.jpg#xywh=160,0,160,90
        """
        guard let index = show.parse(Data(vtt.utf8)) else { fatalError("Expected two tiles") }
        precondition(index.cues.count == 2 && index.accepts(width: 320, height: 90))
        precondition(!index.accepts(width: Int.max, height: 90) && !index.accepts(width: 319, height: 90))
        for bad in ["../2.jpg", "//other.example/2.jpg", "https://other.example/2.jpg", "3.jpg",
                    "2.jpg?auth", "%32.jpg", "/2.jpg", "2.jpg\nother.jpg", "2.jpg#xywh=0,0,1,1"] {
            precondition(show.parse(Data(vtt.replacingOccurrences(of: "2.jpg", with: bad).utf8)) == nil)
        }
        for (from, to) in [("00:01:00.000", "00:00:55.000"), ("WEBVTT", "WEBVTTx"),
                           ("00:00:30.000 -->", "00:00:29.000 -->"), ("00:00:30.000 -->", "00:00:31.000 -->"),
                           ("160,0,160,90", "0,0,160,90"), ("160,0,160,90", "999999999999999999999999,0,160,90")] {
            precondition(show.parse(Data(vtt.replacingOccurrences(of: from, with: to).utf8)) == nil)
        }
        precondition(show.parse(Data(repeating: 0x20, count: TrickplayDownloadBudget.indexBytes + 1)) == nil)

        let jpeg = NSMutableData()
        let context = CGContext(data: nil, width: 320, height: 90, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let destination = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        let bytes = jpeg as Data
        let manifest = Data(vtt.utf8)
        let sheet = await show.fetch(current: { true }) { url, _ in url == show.manifest ? manifest : bytes }
        precondition(sheet?.crop(at: 30)?.width == 160 && sheet?.crop(at: 60) == nil)
        let mismatch = Data(vtt.replacingOccurrences(of: "160", with: "150").utf8)
        let wrongGrid = await show.fetch(current: { true }) { url, _ in url == show.manifest ? mismatch : bytes }
        precondition(wrongGrid == nil)
        let invalidIndex = await show.fetch(current: { true }) { url, _ in
            precondition(url == show.manifest, "An untrusted cue must never trigger a sprite request")
            return Data(vtt.replacingOccurrences(of: "2.jpg", with: "https://other.example/2.jpg").utf8)
        }
        precondition(invalidIndex == nil)
        let oversized = await show.fetch(current: { true }) { url, limit in
            if url == show.manifest { return manifest }
            precondition(url == show.sprite && limit == TrickplayDownloadBudget.spriteBytes)
            return Data(repeating: 0x41, count: limit + 1)
        }
        precondition(oversized == nil)
        let bad = await show.fetch(current: { true }) { _, _ in manifest }
        precondition(bad == nil)
        let denied = await show.fetch(current: { false }) { _, _ in fatalError("Request without consent") }
        precondition(denied == nil)
        let viewer = Viewer()
        let revoked = await show.fetch(current: { viewer.active }) { url, _ in
            precondition(url == show.manifest, "A retired viewer must not request the sprite")
            await viewer.revoke()
            return manifest
        }
        precondition(revoked == nil)
        let switched = Viewer()
        let late = await show.fetch(current: { switched.active }) { url, _ in
            if url == show.manifest { return manifest }
            await switched.revoke()
            return bytes
        }
        precondition(late == nil)
        let cancelled = await Task {
            await show.fetch(current: { true }) { url, _ in
                precondition(url == show.manifest)
                withUnsafeCurrentTask { $0?.cancel() }
                return manifest
            }
        }.value
        precondition(cancelled == nil)
        try checkCallers()
        print("PASS  Self-hosted scrub routes, consent, duration, crop, size and fallback")
    }

    private static func checkCallers() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func read(_ name: String) throws -> String {
            try String(contentsOf: app.appendingPathComponent(name), encoding: .utf8)
        }
        for (file, prefix) in [("Sources/PlayerScreen.swift", "onScrubChanged: { showScrubPreview(at: $0)"),
                               ("SourcesTV/TVPlayerView.swift", "showScrubPreview(at: scrubTarget)")] {
            let player = try read(file)
            precondition(player.contains(prefix) && player.contains("scrubThumbnails.retireHostedPreview()"))
            guard let start = player.range(of: "private func showScrubPreview(at time: Double)"),
                  let end = player.range(of: "private var trickplayLocalCacheKey:", range: start.upperBound..<player.endIndex)
            else { fatalError("The real scrub caller is missing") }
            let body = player[start.upperBound..<end.lowerBound]
            for gate in ["HostedPreviewConsent.shared.grant != nil", "downloadedPlayback == nil", "!isTrailer",
                         "callbackBelongsToCommittedMedia(load)", "assetSanityAttempt.isAccepted(owner: load)",
                         "automaticHistoryDuration(owner: load)", "playbackMutationTarget.stillOwnsCurrentContext",
                         "episodeGeneration: episodeSwitchGeneration", "sourceGeneration: sourceSwitchGeneration"] {
                precondition(body.contains(gate), "Missing player ownership check in \(file)")
            }
        }
        for path in ["SourcesiOS/iOSSettingsView.swift", "SourcesTV/SettingsView.swift"] {
            let settings = try read(path)
            precondition(settings.contains("HostedPreviewSettings()") && settings.contains("Community scrub previews"))
        }
        let consent = try read("SourcesShared/HostedPreviewSettings.swift")
        precondition(!consent.contains("UserDefaults") && !consent.contains("@AppStorage"))
        precondition(consent.contains("!profile.isKids") && consent.contains("Viewer.current() == viewer"))
        let client = try read("SourcesShared/HostedScrubPreview.swift")
        for gate in ["completionHandler(nil)", ".cancelAuthenticationChallenge", "urlCredentialStorage = nil",
                     "httpCookieStorage = nil", "httpShouldHandleCookies = false", "body.append(byte)"] {
            precondition(client.contains(gate))
        }
        precondition(!client.contains("VXProbe") && !client.contains("Authorization"))
        let store = try read("SourcesShared/ScrubThumbnails.swift")
        for gate in ["grant.viewer.target == target", "current() == claim", "claim.localKey == localCacheKey",
                     "captureDurations.duration(for: claim.source) == claim.preview.duration",
                     "hostedFrameToken != showToken", "if !showHostedCrop(at: time) { show(time: time) }"] {
            precondition(store.contains(gate))
        }
    }

    @MainActor private final class Viewer {
        var active = true
        func revoke() { active = false }
    }
}
